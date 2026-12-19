# NakedHyper — Proof Coverage

## 1. GNATprove (implementation-level proof)

- **Project:** `verification/spark/nakedhyper_spark.gpr`.
  - Source dirs: `src/config/<profile>`, `src/core`, `src/arch`, `src/arch/aarch64` (spec-visible only; its body is `SPARK_Mode (Off)`), `src/hypervisor`, `boot`.
  - SPARKNaCl is an externally built contract interface.
- **Settings:** `--level=2 --prover=z3,cvc5,altergo --timeout=30 --memlimit=0`, compiler `-gnato -gnata -gnatwa`.
- **Tools:** GNATprove 14.1.1, Why3 1.6.0+git, Z3 4.13.0, cvc5 1.1.2, Alt-Ergo 2.4.0.
- **Result (reproduced from a clean tree):**

| Profile | Units | VCs | Flow | Provers | Justified | Unproved | `pragma Assume` |
|---|---:|---:|---:|---:|---:|---:|---:|
| production | 14 | 1,041 | 348 | 693 | 0 | 0 | 0 |
| diagnostic | 14 | 1,041 | 348 | 693 | 0 | 0 | 0 |
| *baseline (`f7c7fc5`)* | *8* | *380* | *129* | *251* | *0* | *0* | *0* |

| Category (production) | VCs |
|---|---:|
| Data dependencies | 85 |
| Flow dependencies | 1 |
| Initialization | 196 |
| Run-time checks | 301 |
| Assertions / loop invariants | 105 |
| Functional contracts | 286 |
| Termination | 67 |

### Per-unit prover checks (production)

| Unit | Subprograms / packages analysed | Prover-discharged checks |
|---|---:|---:|
| `nakedhyper_arch_spec` | 28 | 159 |
| `nakedhyper_runtime` | 11 | 142 |
| `nakedhyper_runtime_core` | 25 | 124 |
| `nakedhyper_crypto` | 13 | 71 |
| `nakedhyper_iommu` | 10 | 43 |
| `nakedhyper_partitions` | 15 | 42 |
| `nakedhyper_control` | 5 | 35 |
| `nakedhyper_bus` | 8 | 28 |
| `nakedhyper_s2mmu` | 13 | 20 |
| `nakedhyper_lifecycle` | 13 | 16 |
| `nakedhyper_types` | 7 | 13 |
| `nakedhyper_hw` (contract-only spec) | 2 | 0 |
| `nakedhyper_main`, `nakedhyper_build_config` | 2 | 0 |
| **Total** | **152** | **693** |

### What "proved" covers

- **Absence of runtime errors** in every unit above.
- **Functional contracts**: lease/epoch protocol, stale-exit drop, scrub-plan coverage, entry-PA validation, post-load hash binding, VMCB/context isolation predicates, Stage-2/NPT W^X and hypervisor-frame exclusion, codec round trip (`Hex_Val ∘ Encode_Hex_Byte = id`), production command policy, authentication-before-mutation, nonce monotonicity and anti-rollback.
- **Caller obligations** of the hardware contract `NakedHyper_HW`.
- **Not covered:**
  - the two `SPARK_Mode (Off)` hardware bodies (their contracts are *assumed*; see HARDWARE_TRUST_CONTRACTS.md);
  - SPARKNaCl internals (external);
  - multi-core interleavings (SPARK is sequential; see TLA+);
  - full functional correctness of string formatting beyond the stated postconditions (e.g. `Format_Hex64` proves the format, not the digit values; values are tested).

## 2. Specification vacuity and mutation testing

`verification/spark/test_proof_mutations.py` copies the tree and, for each mutated subprogram, first runs a scoped **control proof** (`--limit-subp=<spec:line>`) of the *unmutated* subprogram under the project's own proof switches; this proof must be clean. It then applies each mutant and requires GNATprove to fail **at the expected check**, matched by a regular expression on file and message.

> [!NOTE]
> An earlier version of this harness ran at `--level=1 --timeout=5` and accepted *any* unproved VC as a catch. Under those weaker settings three mutants (M1, M5, M8) were reported as "caught" by an unrelated assertion that also failed on unmutated code. That evidence was **vacuous**. It was replaced by the control-plus-expected-check design described here.

| ID | Mutation | Expected failing check |
|---|---|---|
| M1 | `pragma Assert (False)` at the end of `Commit_Guest_Step_Exit` | assertion (path reachable ⇒ preconditions satisfiable) |
| M2 | Map hypervisor frame 0 into a cell's Stage-2 table | `Build_Cell_S2_Table` invariant/post (`Table_Out (K) = 0`) |
| M3 | Drop `XN` on writable ARM64 Stage-2 blocks (RWX) | `Encode_ARM64_S2_Block` W^X postcondition |
| M4 | Scrub 16 pages (64 KiB) instead of 512 (baseline B-2) | `Compute_Cell_Scrub_Plan` postcondition |
| M5 | Drop the epoch guard in `Commit_Guest_Step_Exit` (baseline B-1) | `Commit_Guest_Step_Exit` postcondition |
| M6 | VMCB `NP_ENABLE = 0` | `Build_X86_Initial_VMCB` post (`NP_Enable = 1`) |
| M7 | Guest SPSR = EL2h | `Build_ARM64_Initial_Context` post (`M[4:0] = EL1h`) |
| M8 | Accept unsigned `POWEROFF` in production (baseline B-4) | `Parse_Serial_Line` postcondition |

Results of the latest run are recorded in [TCB_MINIMIZATION_REPORT.md](TCB_MINIMIZATION_REPORT.md) §2.

## 3. TLA+ model checking (TLC 2026.12.12, `-workers auto`)

| Spec | Generated | Distinct | Depth | Properties |
|---|---:|---:|---:|---|
| `SpatialIsolation` | 456,926 | 42,875 | 14 | TypeOK, HypervisorSelfProtection, DisjointCellMemory (built + installed), StrictWX, HardwareInstallationConsistency (boot publication, distinct VMIDs), IOMMUDMABounds |
| `CellLifecycleAndRestart` | 11,761 | 2,401 | 17 | NoActiveDMAUnlessRunning, RunningRequiresScrubbedCode, AntiRollbackMonotonicSeq, AuthorizedArenaOnly, FaultedCellsEventuallyRecover (liveness) |
| `NakedBusIPC` | 155,521 | 32,400 | 19 | BoundedRing, NoStaleEpochQueuedOrDelivered |
| `MultiCoreRestartAndExecution` (new) | 12,655 | 4,586 | 19 | NoMemoryScrubWhileGuestExecuting, GuestNeverExecutesScrubbedOrMismatchedRAM, RestartAckImpliesQuiesced, RunningCellIntegrity, MonotonicControlNonce, NonRunningCellsEventuallyRecover (liveness) |
| **Total** | **636,863** | **82,262** | | 0 violations |

Baseline: 3 specs, 256,323 generated / 45,875 distinct. Bounds were changed (SpatialIsolation constants, new spec), so the counts are **not like-for-like**.

**Bounds and abstractions:**
- 2 cells.
- `MaxEpoch = 3`; `MaxNonce = 6` (multi-core) / `MaxSeq` per cfg.
- Each cell's guest core is one process, and Core 0 is the control process.
- The hardware world switch is one atomic step (`WorkerGuestExit`).
- Memory is a per-cell epoch tag (`ramEpoch`), not bytes.
- Sequentially consistent interleaving, justified by lock-protected state under H3.

**Fairness (liveness only):**
- Weak fairness on each guest core's exit.
- Strong fairness on lease commit, restart of faulted cells, quiesce confirmation and scrub/load start.
- Weak fairness on commit.

The nonce budget is bounded to keep the state space finite. Behaviours that exhaust nonces are excluded from liveness by guard (`ReservedNonces`); this is a documented abstraction.

**Refinement:** action-to-subprogram traceability is in each spec header. No mechanical refinement proof between TLA+ and SPARK exists.

## 4. Machine-code proofs

See [ASSEMBLY_VERIFICATION_REPORT.md](ASSEMBLY_VERIFICATION_REPORT.md): 6 theorems `unsat` (3 instruction-level: T01, T03a, T03b; 3 model-based: T02, T04, T05) and 2 sabotage mutants `sat`.

## 5. Testing (empirical, not proof)

- **Host:** 23,899 assertions (baseline 15,100). Covers:
  - exhaustive hex bijection over 0..255 and 256 characters;
  - 1,000 fuzzed hex frames and 2,000 fuzzed control frames;
  - 5,000-step partition/lifecycle stress;
  - a stale-epoch regression for B-1;
  - entry-PA and RAM-hash fault injection for B-3;
  - production policy checks for B-4;
  - full scrub-plan checks for B-2;
  - VMCB/ARM64 context/exit decoders;
  - a 5,000-step randomized multi-core lease/restart/upgrade interleaving with injected RAM corruption.
- **QEMU** (both architectures):
  - production fail-closed suite;
  - 25-cycle concurrent restart stress with replay and rollback attempts each cycle, while Cell 2 runs and receives IPC;
  - diagnostic Stage-2/NPT fault containment, anti-replay (including nonce burn on rejected commands), anti-rollback, unknown-hash and invalid entry-PA rejection.

---

## Fractional CPU Extension Update (2026-12-19)

| Profile | Units | VCs | Flow | Provers | Justified | Unproved | `pragma Assume` |
|---|---:|---:|---:|---:|---:|---:|---:|
| production | 16 | 1,834 | 535 (29%) | 1,299 (71%) | 0 | 0 | 0 |
| diagnostic | 16 | 1,834 | 535 (29%) | 1,299 (71%) | 0 | 0 | 0 |

New verified units:
- `nakedhyper_sched` — bounded deterministic per-core scheduler, centi-CPU fixed-point arithmetic, integer tick accounting, admission control, strict & optional work-conserving dispatch, inductive prefix sums, and ghost theorems (budget conservation, strict-mode isolation, mutual exclusion, bounded period overrun, bounded dispatch window).
- `nakedhyper_hw_policy` — pure integer hardware-policy unit extracted from `SPARK_Mode Off` bodies (elapsed/Hz clamping, ARM64 `CNTHP_TVAL_EL2` quantum calculation, GICv2 SGI/IAR policy, x86 LAPIC count/Hz derivation).

Extended specification mutation suite (`verification/spark/test_proof_mutations.py`): **10/10** unmutated controls proved cleanly; **12/12** mutants caught (`M1`–`M10` in full run + `M11`–`M12` targeted after aligning `M11`'s regex with the exact `VMCB_Read_U32` postcondition check):
- `M9_SCHED_OVERCOMMIT_ADMISSION`: caught by range check on `S.Allocated_Share + Share`.
- `M10_STRICT_MODE_SLACK_THEFT`: caught by `Dispatch_Next_Cell` postcondition.
- `M11_X86_PREEMPT_INTR_OMITTED`: caught by `Build_X86_Initial_VMCB` `VMCB_Off_Intercept_Misc1` postcondition.
- `M12_DEDICATED_FRACTIONAL_CORE_MIX`: caught by `Assign_Fractional_Core` postcondition.

Extended TLA+ model checking (TLC, 5 specs): `SpatialIsolation`, `CellLifecycleAndRestart`, `NakedBusIPC`, `MultiCoreRestartAndExecution`, and `TemporalPartitioningAndPreemption` — **2,560,503** states generated (**226,118** distinct), **0** violations.
