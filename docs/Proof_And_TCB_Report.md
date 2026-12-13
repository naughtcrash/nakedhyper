# NakedHyper Formal Verification, Threat Model & Trusted Computing Base (TCB) Report

## 1. SPARK Implementation-Level Proof Summary (`gnatprove` 14.1.1)

- **Project File:** `verification/spark/nakedhyper_spark.gpr` (verified against `SPARKNaCl 4.0.1` contracts)
- **SMT Provers:** Z3 `4.13.0`, cvc5 `1.1.2`, Alt-Ergo `2.4.0` (`--level=2`)
- **Units Analyzed:** **`8` / `8` (`100% SPARK_Mode => On`)**
- **`pragma Assume` Statements:** **`0`**
- **Justified / Suppressed Obligations:** **`0`**
- **Unproved Verification Conditions:** **`0`**

| Proof Category | Total VCs | Flow Analysis | SMT Provers (`Z3` / `cvc5` / `Alt-Ergo`) | Justified | Unproved |
| :--- | :---: | :---: | :---: | :---: | :---: |
| Data Dependencies | `39` | `39` | `0` | `0` | **`0`** |
| Initialization | `55` | `55` | `0` | `0` | **`0`** |
| Run-time Checks (bounds, overflow, range, division) | `147` | `0` | `147` (Z3 94%, cvc5 2%, Alt-Ergo 2%, Trivial 1%) | `0` | **`0`** |
| Assertions & Loop Invariants | `40` | `0` | `40` (Z3 75%, Trivial 15%, cvc5 7%, Alt-Ergo 3%) | `0` | **`0`** |
| Functional Contracts (`Pre` / `Post`) | `64` | `0` | `64` (Z3 79%, cvc5 15%, Trivial 6%, Alt-Ergo 1%) | `0` | **`0`** |
| Termination (`Always_Terminates`) | `35` | `35` | `0` | `0` | **`0`** |
| **Total** | **`380`** | **`129` (34%)** | **`251` (66%)** | **`0`** | **`0`** |

---

## 2. Key Proved Separation-Kernel Properties

1. **Spatial Memory & CPU Core Non-Interference (`NakedHyper_Partitions`):**
   - `Theorem_Hypervisor_Frame_Isolation`: Frames `0 .. 7` (`0 .. 16 MiB` hypervisor code/data/page tables) are permanently owned by `Frame_Hypervisor` and never owned by any guest cell.
   - `Theorem_Disjoint_Cell_Memory`: For all `Cell_A /= Cell_B` and all `F in Frame_Index`, `not (Cell_Owns_Frame (P, Cell_A, F) and Cell_Owns_Frame (P, Cell_B, F))`.
   - `Theorem_Disjoint_Core_Pinning`: Core `0` is reserved for the hypervisor control plane, and no guest core `1 .. 15` can be assigned to two cells simultaneously.
2. **Hardware Second-Level MMU Bitwise Correctness & `W^X` (`NakedHyper_S2MMU`):**
   - Proves exact physical address encoding/extraction and hardware `W^X` (`not (Writable and Executable)`) for both **ARMv8-A `EL2` Stage-2 2 MiB block descriptors (`VTTBR_EL2`)** and **`x86-64` AMD-V Nested Page Table (`NPT`) 2 MiB PDE descriptors (`N_CR3`)**.
   - Proves `Build_Cell_S2_Table` emits `0` (hardware fault) for every hypervisor frame and every frame not owned by `Cell`.
3. **IOMMU DMA Bounds & Pre-Restart Quiescing (`NakedHyper_IOMMU`):**
   - Proves `Authorize_DMA_Transfer` holds only when the device is assigned, `DMA_Enabled = True`, the target frame belongs to the device's owner cell (never hypervisor or another cell), and write-DMA targets `Perm_RW` RAM.
   - Proves `Quiesce_Cell_Devices` establishes `All_Cell_Devices_Quiesced` without affecting sibling cells' active devices.
4. **Independent Cell Restart, Crash Quarantine & Stateful Arena Survival (`NakedHyper_Lifecycle`, `NakedHyper_Bus`):**
   - Proves `Trap_Cell_Fault`, `Begin_Cell_Restart`, `Mark_Cell_Frames_Scrubbed`, and `Complete_Cell_Reload_And_Boot` on `Cell` preserve `H.Cells (Other) = H'Old.Cells (Other)` for every `Other /= Cell`.
   - Proves a restarting cell cannot re-enter `Cell_Running` until `All_Cell_Devices_Quiesced` and `Code_Scrubbed` hold.
   - Proves `Bus_Notify_Cell_Restart` increments `Epoch` and scrubs in-flight messages on channels touching `Cell` while leaving channels between unrelated cells unchanged.
5. **Cryptographic Control Plane & Anti-Rollback Cell Manifests (`NakedHyper_Crypto`, `NakedHyper_Control`):**
   - Proves unauthenticated or replayed signed control frames leave `Hypervisor_State` completely unchanged (`H = H'Old`), and `Verify_Signed_Cell_Manifest` enforces `Verified_Seq > Installed_Seq`.

---

## 3. System-Level TLA+ Model Checking (`TLC` 2026.10.06)

| Specification | States Generated | Distinct States | Depth | Verified Properties | Result |
| :--- | :---: | :---: | :---: | :--- | :---: |
| `SpatialIsolation.tla` | `80,361` | `8,575` | `10` | `TypeOK`, `HypervisorSelfProtectionInvariant`, `DisjointCellMemoryInvariant`, `StrictWXHardwareInvariant`, `IOMMUDMABoundsInvariant` | **PASS (`0` errors)** |
| `CellLifecycleAndRestart.tla` | `20,441` | `4,900` (`9,800` temporal) | `17` | `TypeOK`, `NoActiveDMAUnlessRunningInvariant`, `RunningRequiresScrubbedCodeInvariant`, `AntiRollbackMonotonicSeqInvariant`, `FaultedCellsEventuallyRecover` | **PASS (`0` errors)** |
| `NakedBusIPC.tla` | `155,521` | `32,400` | `17` | `TypeOK`, `BoundedRingInvariant`, `NoStaleEpochQueuedOrDeliveredInvariant` | **PASS (`0` errors)** |

---

## 4. Trusted Computing Base (TCB) & Known Limitations

- **Non-SPARK Hardware TCB (`SPARK_Mode => Off`):**
  - `src/arch/aarch64/el2_boot.S` & `nakedhyper_hw.adb`: ARMv8-A `EL2` Stage-1 `W^X` boot, `PSCI CPU_ON` (`SMC`), `PL011` UART, and `VBAR_EL2` / `TPIDR_EL2` world-switch into `EL1h` under `VTTBR_EL2`.
  - `src/arch/x86_64/svm_lowlevel.S` & `nakedhyper_hw.adb` + `vendor/nakedcore`: x86-64 Ring-0 boot, Local APIC SMP, `VMCB` setup, and `VMRUN` world-switch under `N_CR3` (`NPT`).
  - `src/hypervisor/nakedhyper_runtime.adb`: Multi-core spinlock serialization and serial command framing around the verified `SPARK` state machine.
- **Scope & Limitations:**
  - Microarchitectural timing side channels (shared LLC, interconnect bandwidth, speculative execution) are outside the scope of logical/spatial Stage-2 MMU proofs.
  - Physical Intel VT-d / ARM SMMUv3 hardware DMA remapping register programming on multi-vendor server chipsets and Intel `VMX` (`VMLAUNCH`/`EPT` alongside AMD-V `SVM`/`NPT`) are planned for physical server hardware validation.
