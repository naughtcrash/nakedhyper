# NakedHyper — TCB Minimization & Verification Final Report

**Target Architecture Support:** `x86-64` (AMD-V SVM + Hardware NPT) & `ARM64` (ARMv8-A EL2 + `VTTBR_EL2` Stage-2 MMU)  
**Baseline Commit:** `f7c7fc545cdaf95d8aac41d5b33525cf00fc856b` (`vendor/nakedcore` `275ba023d54f7a4e05916125c131bd3412d8739f`)

---

## 1. Executive Summary & Architectural Transformation

At baseline, NakedHyper proved only `src/core` (`2,001` ELOC across `8` units) while leaving the entire multi-core hypervisor runtime (`src/hypervisor/nakedhyper_runtime.adb`), boot entrypoint (`boot/nakedhyper_main.adb`), and all architecture construction/decoding logic (`src/arch/nakedhyper_hw.ads`, `aarch64/nakedhyper_hw.adb`, `x86_64/nakedhyper_hw.adb`) outside SPARK (`1,162` unverified Ada ELOC) and compiling both bare-metal images with `-gnatp` (global suppression of Ada runtime checks). That unverified perimeter contained several concrete security defects documented in [TCB_BASELINE.md](TCB_BASELINE.md) (**B-1** through **B-8**).

Through incremental refactoring across Phases A–L:
- **100% of the hypervisor runtime and entry point** (`boot/nakedhyper_main.adb`, `nakedhyper_runtime.ads/.adb`, `nakedhyper_runtime_core.ads/.adb`) moved into **`SPARK_Mode (On)`** (`0` unverified Ada ELOC remaining in `src/hypervisor/` and `boot/` — **`-100%`**).
- **100% of architecture-specific data construction, validation & exit decoding** (`NakedHyper_Arch_Spec`: byte-packed VMCB accessors eliminating all 5 raw VMCB `Address` overlays, NPT/Stage-2 L1/PML4/PDPT/PD hierarchy construction, ARM64 guest context & `VTTBR_EL2` encoding, `Decode_*_Guest_Exit`, full `512 x 4 KiB` (`2 MiB`) frame scrubbing planner `Compute_Cell_Scrub_Plan`, `Entry_PA` and boot config validators) moved into **`SPARK_Mode (On)`**.
- **`src/arch/nakedhyper_hw.ads`** became a **`SPARK_Mode (On)` contract-only hardware boundary** (`170` ELOC, `6` `Abstract_State` partitions, `6` ghost queries, `15` typed primitives with zero raw address parameters and zero `access procedure` callbacks), leaving only thin leaf wrappers in `aarch64/nakedhyper_hw.adb` (`333` ELOC) and `x86_64/nakedhyper_hw.adb` (`278` ELOC).
- **Overall unverified hypervisor Ada ELOC dropped `47.4%` (`1,162 -> 611` ELOC)** and **combined unverified hypervisor implementation ELOC (Ada + assembly) dropped `32.6%` (`1,626 -> 1,096` ELOC)**, even after adding defensive bounds/hashing/quiescence hardening and cache-coherence maintenance (`nh_arm64_sync_code_range`).
- **`-gnatp` was removed** from both bare-metal GPRs (`-gnato` + full Ada runtime checks enabled, backed by a deterministic fail-safe `Last_Chance_Handler` fixed to use `smc #0` at ARM64 EL2).

---

## 2. Success Metrics (Baseline vs. Final)

All Ada/Assembly ELOC counts were measured identically across baseline commit `f7c7fc5` and final source using `tools/tcb_minimization_gate.py`'s comment-stripping ELOC counter. All performance numbers distinguish Host-native microbenchmarks from 4-core QEMU 10.2.1 TCG emulation.

| Metric | Baseline | Final | Change / Improvement |
|---|---|---|---|
| **Verified Ada executable LOC** (`nakedhyper_spark.gpr`) | `2,001` ELOC (`8` units, `src/core` only) | `4,699` ELOC (`14` units: `4,529` proved impl/core + `170` `hw.ads` contracts) | **`+134.8%`** (`+2,698` ELOC verified) |
| **Unverified Ada executable LOC** (`src/` + `boot/`) | `1,162` ELOC (`6` files; `450` runtime, `5` main, `55` hw.ads, `652` hw.adb) | `611` ELOC (`2` thin `hw.adb` leaf bodies; **`0`** runtime/main ELOC) | **`-47.4%`** overall (**`-100.0%`** runtime & entry) |
| **Unverified assembly LOC** (`el2_boot.S` + `svm_lowlevel.S`)* | `464` ELOC (`378` ARM64 + `86` x86-64) | `485` ELOC (`399` ARM64 + `86` x86-64; `+21` ELOC for `Core_ID` guard, `dc cvau`, async `esr_el2=0`) | `+4.5%` asm (**`-32.6%`** combined Ada+Asm TCB `1,626 -> 1,096`) |
| **Security-critical unverified functions** | `58` Ada subprogram bodies (`1` main + `11` runtime + `46` hw) + `12` asm code globals | `43` thin leaf hardware wrappers (`24` ARM64 + `19` x86; **`0` runtime/policy/main**) + `13` asm code globals | **`-100.0%`** runtime/policy functions; `-25.9%` Ada bodies |
| **Contract-only hardware interfaces** | `0` SPARK-annotated interfaces (`hw.ads` `55` ELOC, unannotated) | `1` unit (`nakedhyper_hw.ads`, `170` ELOC, `15` contracts + `6` ghost queries, `6` `Abstract_State`) | `0 -> 1` formal HW trust boundary |
| **Proved verification conditions** (`GNATprove`) | `380 / 380` (`129` flow, `251` prover) | **`1,041 / 1,041`** (`348` flow, `693` prover, in **both** `production` & `diagnostic`) + `6/6` ISA SMT theorems | **`+173.9%`** SPARK VCs (+`8/8` mutation checks) |
| **Unproved verification conditions** | `0` (with `18` flow warnings) | **`0`** (`0` unproved, `0` justified, `0` `pragma Assume`, **`0` warnings**) | Clean `0` unproved & `0` flow warnings |
| **Trusted assumptions** | `8` implicit undocumented assumptions (`A1–A8`) + global `-gnatp` | `11` explicit bounded assumptions (`H1–H11`; `A1 -gnatp` & embedded root seed eliminated; `B-8` hardened) | Explicit contract boundary ([HARDWARE_TRUST_CONTRACTS.md](HARDWARE_TRUST_CONTRACTS.md)) |
| **TLA+ states explored** (`TLC`) | `256,323` generated (`45,875` distinct, `3` specs) | `636,863` generated (`82,262` distinct, `4` specs incl. `MultiCoreRestartAndExecution`) | `+148.5%` generated (expanded specs/bounds; not like-for-like) |
| **Runtime checks enabled** | Disabled globally (`-gnatp` on both bare-metal GPRs) | **Enabled (`100%`)** on both builds (`-gnatp` removed, `-gnato` active, fail-safe `smc #0` LCH) | Full runtime checks + CI ratchet |
| **Executable footprint** (`production` ELF / `PT_LOAD` RAM) | x86-64: `191,544 B` / `1,757,184 B`; ARM64: `137,800 B` / `1,265,664 B` | x86-64: `205,936 B` / `1,769,472 B`; ARM64: `152,608 B` / `1,277,952 B` | `+7.5%` / `+10.7%` ELF; `+0.7%` / `+1.0%` RAM |
| **Restart latency** (QEMU TCG `p50` signed `Begin_Restart` / Host `p50`) | QEMU x86-64: `18.77 ms`; ARM64: `14.17 ms`; Host: `34.16 us` | QEMU x86-64: `27.13 ms`; ARM64: `22.34 ms`; Host: `35.87 us` | `+44.5%` / `+57.7%` TCG (explicit lease quiesce wait fixing **B-1**) |
| **IPC throughput** (`NakedBus` `128 B` msgs/s) | QEMU x86-64: `1,701.2`; ARM64: `763.9`; Host: `106,116 msgs/s` | QEMU x86-64: `1,881.9`; ARM64: `794.2`; Host: `102,700 msgs/s` | No regression (`+10.6%` / `+4.0%` TCG noise; `-3.2%` Host) |

*\*Untrusted guest test payloads (`171` ELOC `guest_cells_*.S`) run strictly unprivileged in guest mode outside the hypervisor TCB. Linked `NakedCore` dependency remains ratcheted at `3,838` Ada ELOC (`+8` ELOC from fixing EL2 `smc #0` in `runtime_aarch64/last_chance_handler.adb`) and `482` Asm ELOC (`boot_entry.S`).*

### Hermetic SPARK Specification Non-Vacuity & Mutation Suite (`verification/spark/test_proof_mutations.py`)
Every mutation was verified on a clean per-run workspace after confirming the unmutated unit proves cleanly:
- `M1_NON_VACUITY_WITNESS`: **CAUGHT** (`nakedhyper_runtime_core.adb:450:07: assertion might fail`)
- `M2_HYPERVISOR_FRAME_LEAK`: **CAUGHT** (`nakedhyper_s2mmu.adb:90:52: loop invariant might fail in first iteration, cannot prove Table_Out (K) = 0`)
- `M3_STAGE2_WX_VIOLATION`: **CAUGHT** (`nakedhyper_s2mmu.ads:79:29: postcondition might fail, cannot prove not (ARM64_S2_Is_Writable ...`)
- `M4_PARTIAL_64K_SCRUB_REGRESSION`: **CAUGHT** (`nakedhyper_arch_spec.ads:188:29: postcondition might fail, cannot prove Scrub_Plan_Covers_Required_Regions (Plan_Out)`)
- `M5_STALE_EPOCH_EXIT_REGRESSION`: **CAUGHT** (`nakedhyper_runtime_core.ads:337:20: postcondition might fail, cannot prove Stale_Dropped_Out`)
- `M6_X86_NPT_DISABLED_VMCB`: **CAUGHT** (`nakedhyper_arch_spec.ads:419:16: postcondition might fail, cannot prove VMCB_Read_U64 (VMCB, VMCB_Off_NP_Enable) = 1`)
- `M7_ARM64_EL2_PRIVILEGE_ESCALATION`: **CAUGHT** (`nakedhyper_arch_spec.ads:241:16: postcondition might fail, cannot prove (Ctx (33) and 16#0000_001F#) = 16#0000_0005#`)
- `M8_UNSIGNED_PROD_POWEROFF_LEAK`: **CAUGHT** (`nakedhyper_runtime_core.ads:165:29: postcondition might fail, cannot prove Kind_Out not in Serial_Cmd_Diag_Inject_Fault | Serial_Cmd_Diag_Poweroff`)

---

## 3. Epistemic Classification: Proved vs. Checked vs. Tested vs. Assumed

| Category | Exact Scope & Claim |
|---|---|
| **Mathematically Proved (SPARK / GNATprove)** | Absence of runtime errors and functional contracts across all `14` verified Ada units (`1,041/1,041` VCs, both `production` and `diagnostic` profiles): disjoint core/frame partitioning, `W^X` Stage-2/NPT block & hierarchy builders, `VMCB`/`ARM64_Guest_Ctx` isolation invariants, `512 x 4 KiB` (`2 MiB`) scrub plan construction, `Entry_PA` validation, post-load SHA-256 verification before epoch increment, per-thread execution lease & stale-epoch exit drop, authentication-before-mutation, monotonic nonce burning, anti-rollback (`Build_Seq > Installed_Seq`), bijective hex codecs, `production` unsigned command lockout, and caller preconditions of `NakedHyper_HW`. |
| **Machine-Checked at ISA / Object Level (`Z3` / `cvc5`)** | Over disassembled `.o` binaries (`svm_lowlevel.o`, `el2_boot.o`, `boot_entry.o`): instruction-level symbolic proofs of `nh_x86_svm_vmrun` (T01, 48 insns), `nh_el2_run_guest` (T03a, 47 insns), and `vector_table_el2` / `.Lel2_lower_async` / `.Lel2_lower_sync` (T03b, 62 insns, compositional with T03a, proving async `ESR_EL2 = 0` anti-spoofing and `HCR_EL2.VM = 0`); plus semantic-model verification tied to extracted binary constants/literals for `nh_x86_svm_enable_core`/`has_svm_npt` (T02), `nh_arm64_sync_code_range` + `_el2_ap_entry` stack guard (T04), and Stage-1 `W^X` + guard pages + `0x8000` trampoline lockdown (T05). `2/2` sabotage mutants rejected (`sat`). See [ASSEMBLY_VERIFICATION_REPORT.md](ASSEMBLY_VERIFICATION_REPORT.md). |
| **Model-Checked (`TLA+` / `TLC`)** | System-level state-machine properties under bounded 2-cell / finite-epoch / finite-nonce SC abstractions (`636,863` generated states, `0` errors) across `SpatialIsolation`, `CellLifecycleAndRestart`, `NakedBusIPC`, and `MultiCoreRestartAndExecution` (race freedom between `HW_Scrub_And_Load_Cell_Payload` and active `WorkerGuestExit`, stale-exit drop, non-stale restart acknowledgement, live-upgrade atomicity, temporal recovery under fairness). *Not an implementation refinement proof.* |
| **Empirically Tested (Host & QEMU TCG)** | `23,899` host assertions (`5,000`-step state fuzz + `2,000` random control frames + `1,000` hex fuzz + `5,000`-step concurrent lease/restart/hash-fault-injection race test) + unmocked 4-core QEMU `ARM64 EL2` (`VTTBR_EL2`) and `x86-64 AMD-V` (`SVM`+`NPT`) suites covering production fail-closed rejections, 25-cycle concurrent restart stress, hardware Stage-2/NPT rogue-read fault containment, anti-replay, anti-rollback, unknown-hash & bad `Entry_PA` rejection, persistent arena survival, and signed shutdown. |
| **Explicitly Assumed (`H1–H11`)** | Silicon MMU/NPT enforcement (`H1`), `VA = PA` Stage-1 identity map (`H2`), hardware lock atomicity & acquire/release ordering (`H3`), TLB/I-cache coherence (`H4`), PSCI/UART/LAPIC firmware/platform (`H5`), GNAT codegen & RTS (`H6`), `SPARKNaCl` functional soundness (`H7`), linker symbol payload framing (`H8`), static stack sufficiency (`H9`), guest trap-back liveness (`H10`), and DMA policy vs. hardware IOMMU (`H11`). |
| **Unverified / Known Residual Gaps (`L-1..L-5`)** | (1) `L-1`: No guest preemption timer/IRQ intercept (`HCR_EL2.IMO = 0` / VMCB `INTR` off), so a non-yielding guest blocks restart availability while failing closed; (2) `L-2`: No hardware IOMMU (SMMU / AMD-Vi) driver is programmed; (3) `L-3`: Axiomatic weak-memory proof omitted (requires Sail/herd7); (4) `L-4`: Physical server silicon validation not yet run (reproducible runbook provided in [PERFORMANCE_COMPARISON.md](PERFORMANCE_COMPARISON.md)); (5) `L-5`: Development test root public key pinned for CI/QEMU; production builds must re-pin an offline key. |

---

## 4. Automated CI Enforcement (`tcb-minimization`)

The mandatory gate [tools/tcb_minimization_gate.py](../tools/tcb_minimization_gate.py) (enforced in both [tools/ci_verify_all.sh](../tools/ci_verify_all.sh) Gate 7 and `.github/workflows/ci.yml` job `tcb-minimization`, accompanied by negative self-test [tools/test_tcb_gate.sh](../tools/test_tcb_gate.sh)) fails CI on any unauthorized TCB expansion:
- Rejects any Ada unit missing an explicit `SPARK_Mode` or silently excluded from `nakedhyper_spark.gpr`.
- Rejects any `pragma Assume`, `pragma Annotate (GNATprove, ...)`, unproved VC, justified VC, or `-gnatp` in bare-metal `.gpr` files.
- Rejects any private signing seed literal inside hypervisor sources.
- Enforces per-file and total ceilings on unverified Ada ELOC, assembly ELOC, `Import`s, `Address` overlays, inline `Asm`, and `Unchecked_Conversion` across both `NakedHyper` and linked `NakedCore` against [verification/tcb_budget.json](../verification/tcb_budget.json), requiring explicit reviewed justification for every trusted item, and publishes `build/tcb/tcb_report.json` + `build/tcb/tcb_report.md`.

---

## Fractional CPU Extension Update (2026-12-19)

Ratcheted metrics in `verification/tcb_budget.json` (passing both `tcb_minimization_gate.py` and `test_tcb_gate.sh` 9/9 negative self-tests):

| Metric | Prior Baseline | Fractional CPU | Delta / Rationale |
|---|---:|---:|---|
| `nakedhyper_verified_ada_eloc` | 4,699 | **8,265** | +3,566 (scheduler, hw policy, runtime coupling, ghost lemmas) |
| `nakedhyper_unverified_ada_eloc` | 611 | **933** | +322 (`aarch64`/`x86_64` timer/IPI/SIMD leaf adapters; pure policy extracted to `NakedHyper_HW_Policy`) |
| `nakedhyper_unverified_asm_eloc` | 485 | **624** | +139 (`el2_boot.S` 399→510, `svm_lowlevel.S` 86→114 for EL2 IRQ vector & SIMD/FPU save/restore) |
| `nakedhyper_spark_off_units` | 2 | **2** | Unchanged |
| `nakedhyper_contract_only_interfaces` | 1 | **1** | Unchanged |
| `nakedhyper_unchecked_conv` | 0 | **0** | Unchanged |
| `nakedhyper_inline_asm` | 8 | **8** | Unchanged |
| `nakedcore_unverified_ada_eloc` | 3,838 | **3,838** | Unchanged |
| `nakedcore_unverified_asm_eloc` | 482 | **482** | Unchanged |
