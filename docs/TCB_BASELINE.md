# NakedHyper — Phase A Trusted Computing Base (TCB) & Verification Baseline

This document records the unmodified baseline of `nakedhyper` and its `vendor/nakedcore` submodule prior to any refactoring, TCB minimization, or security remediation.

---

## 1. Repository State, Toolchain Versions & Build Configurations

### 1.1 Commit Hashes
| Repository | Path | Baseline Commit SHA |
| :--- | :--- | :--- |
| `nakedhyper` | `/` | `f7c7fc545cdaf95d8aac41d5b33525cf00fc856b` |
| `nakedcore` (submodule) | `vendor/nakedcore` | `275ba023d54f7a4e05916125c131bd3412d8739f` |
| `SPARKNaCl` (vendored) | `crypto/sparknacl` | `4.0.1` (bundled at root commit `f7c7fc54`) |

### 1.2 Host & Verification Toolchain Versions
| Tool | Exact Version Recorded |
| :--- | :--- |
| Host OS / Kernel | Ubuntu 26.04.1 LTS, `Linux 7.0.0-48-generic x86_64 GNU/Linux` |
| Alire | `alr 2.1.1` |
| Host GNAT Native | `gcc (GCC) 14.2.0` (`gnat_native 14.2.1`) |
| GPRbuild | `GPRBUILD 26.0.0 (2026-04-15) (x86_64-pc-linux-gnu)` |
| GNATprove / Why3 | `gnatprove 14.1.1` (`Why3 for gnatprove version 1.6.0+git`) |
| SMT Solver — Z3 | `Z3 version 4.13.0 - 64 bit` |
| SMT Solver — cvc5 | `cvc5 version 1.1.2` |
| SMT Solver — Alt-Ergo | `Alt-Ergo version 2.4.0` |
| Bare-Metal x86-64 Cross GNAT | `x86_64-elf-gcc (GNAT-FSF-builds) 16.1.0` |
| Bare-Metal ARM64 Cross GNAT | `aarch64-elf-gcc (GNAT-FSF-builds) 16.1.0` |
| QEMU System Emulators | `QEMU emulator version 10.2.1 (Debian 1:10.2.1+ds-1ubuntu3.4)` (`x86_64` & `aarch64`) |
| Java Runtime (for TLC) | `OpenJDK 25.0.4.1 (2026-08-18 LTS)` |
| TLA+ TLC Model Checker | `TLC2 Version 2026.12.12.194819 (rev: 3ebc60c)` (`tla2tools.jar v1.8.0`) |
| Python | `Python 3.14.4` |

### 1.3 Baseline Build & Proof Configurations
- **SPARK Formal Verification (`verification/spark/nakedhyper_spark.gpr`):**
  - `Source_Dirs`: `("../../src/core")` only (excludes `src/hypervisor`, `src/arch`, `boot`).
  - External library: `sparknacl_extern.gpr` (`Externally_Built => "true"`, compiled separately by `sparknacl_build.gpr` with `-gnat2022 -O2 -gnatp`).
  - Compiler switches: `-gnat2022 -gnato -gnata -gnatwa`.
  - Prove switches: `--level=2 --prover=z3,cvc5,altergo --timeout=30 --counterexamples=off --warnings=continue`.
- **Bare-Metal x86-64 (`boot/nakedhyper_x86_64.gpr`):**
  - Target/RTS: `--target=x86_64-elf --RTS=vendor/nakedcore/runtime`, `NAKEDCORE_PROFILE=multicore`, `NC_MOD_MULTICORE=true`.
  - Compiler switches: `-gnat2022 -O2 -mno-red-zone -mcmodel=kernel -fno-pic -fno-pie -ffunction-sections -fdata-sections -gnatp -gnatec=../vendor/nakedcore/runtime/gnat.adc`.
  - Note: `-gnatp` globally suppresses all Ada runtime checks.
- **Bare-Metal ARM64 (`boot/nakedhyper_aarch64.gpr`):**
  - Target/RTS: `--target=aarch64-elf --RTS=vendor/nakedcore/runtime_aarch64`.
  - Compiler switches: `-gnat2022 -O2 -fno-pic -fno-pie -ffunction-sections -fdata-sections -gnatp -gnatec=../vendor/nakedcore/runtime_aarch64/gnat.adc`.
  - Note: `-gnatp` globally suppresses all Ada runtime checks.
- **Freestanding Runtime Restrictions (`gnat.adc` on both architectures):**
  - `No_Exception_Propagation`, `No_Finalization`, `No_Tasking`, `No_Protected_Types`, `No_Delay`, `No_Implicit_Heap_Allocations`, `Discard_Names`.

---

## 2. Baseline Execution of Existing 7 CI Gates

All 7 existing CI verification gates were executed on the unmodified repository:

| Gate | Description | Baseline Status | Baseline Result Summary |
| :---: | :--- | :---: | :--- |
| **1** | `NakedCore` Freestanding SMP Runtimes | **PASS** | Built `runtime/adalib/libgnat.a` (`x86_64-elf`) and `runtime_aarch64/adalib/libgnat.a` (`aarch64-elf`). |
| **2** | `GNATprove` on `verification/spark/nakedhyper_spark.gpr` | **PASS (with 18 flow warnings)** | `8` units (`src/core` only), `380 / 380` VCs proved (`129` flow, `251` SMT; `0` unproved, `0` justified, `0` `pragma Assume`, max steps `3274`). |
| **3** | `TLA+` / `TLC` Model Checking (3 specs) | **PASS** | `SpatialIsolation.tla` (`80,361` gen / `8,575` distinct, depth `10`), `CellLifecycleAndRestart.tla` (`20,441` gen / `4,900` distinct / `9,800` temporal, depth `17`), `NakedBusIPC.tla` (`155,521` gen / `32,400` distinct, depth `17`). Total: **`256,323` states generated (`45,875` distinct), `0` errors**. |
| **4** | Host Unit, Property-Based, Fuzz & Tamper Suite | **PASS** | `15,100 / 15,100` assertions passed (`5,000` randomized lifecycle/MMU steps + `2,000` fuzzed control frames). |
| **5** | Bare-Metal Build + Zero-OS `W^X` ELF Audit + Signing | **PASS** | `x86_64` ELF (`191,544 B`, 3 `W^X` `PT_LOAD` segments, Multiboot2+PVH, zero syscalls) & `aarch64` ELF (`137,800 B`, 3 `W^X` `PT_LOAD` segments, ARM64 Image magic, zero syscalls). |
| **6** | Bare-Metal 4-Core `ARM64 EL2` (`VTTBR_EL2`) QEMU Suite | **PASS** | Booted Cortex-A57 in `EL2`, ran 2 concurrent EL1h guest cells, caught cross-cell Stage-2 fault at `0x41400000` while Cell 2 ran `317 -> 1067` ticks, verified Ed25519 anti-replay/tamper/anti-rollback, upgraded Cell 1 `V1 -> V2` preserving arena `664 -> 1336`. |
| **7** | Bare-Metal 4-Core `x86-64 AMD-V SVM` (`NPT`) QEMU Suite | **PASS** | Booted EPYC `+svm`, ran 2 concurrent SVM guest cells under `N_CR3`, caught cross-cell `VMEXIT_NPF` (`0x400`) at `0x01400000` while Cell 2 ran `816 -> 2349` ticks, verified Ed25519 anti-replay/tamper/anti-rollback, upgraded Cell 1 `V1 -> V2` preserving arena `1453 -> 3131`. |

### 2.1 Baseline GNATprove VC Breakdown (`verification/spark/obj/gnatprove/gnatprove.out`)
| Category | Total VCs | Flow Analysis | SMT Provers (`Z3` / `cvc5` / `Alt-Ergo`) | Justified | Unproved |
| :--- | ---: | ---: | :--- | ---: | ---: |
| Data Dependencies | `39` | `39` | `0` | `0` | `0` |
| Initialization | `55` | `55` | `0` | `0` | `0` |
| Run-time Checks | `147` | `0` | `147` (`Z3 95%`, `cvc5 3%`, `Trivial 1%`, `Alt-Ergo <1%`) | `0` | `0` |
| Assertions | `40` | `0` | `40` (`Z3 75%`, `Trivial 15%`, `cvc5 10%`) | `0` | `0` |
| Functional Contracts | `64` | `0` | `64` (`Z3 78%`, `cvc5 16%`, `Trivial 6%`) | `0` | `0` |
| Termination | `35` | `35` | `0` | `0` | `0` |
| **Total** | **`380`** | **`129` (34%)** | **`251` (66%)** | **`0`** | **`0`** |

---

## 3. Baseline Footprint, Memory Consumption & Performance Measurements

### 3.1 Executable Footprint & Static Memory Consumption
| Metric | `x86-64` (`boot/build/nakedhyper.elf`) | `ARM64` (`boot/build/aarch64/nakedhyper.elf`) |
| :--- | ---: | ---: |
| ELF File Size on Disk | `191,544 B` (`187.05 KiB`) | `137,800 B` (`134.57 KiB`) |
| `.boot` Section | `1,522 B` | `6,440 B` |
| `.text` Section | `49,152 B` | `28,672 B` |
| `.rodata` (+ `.note.Xen` on x86) | `8,148 B` | `8,192 B` |
| `.data` Section | `106,496 B` | `73,728 B` |
| `.bss` Section (Stacks + Page Tables + State) | `1,589,248 B` (`1.52 MiB`) | `1,146,880 B` (`1.09 MiB`) |
| Total `size` Decimal (`text + data + bss`) | `1,754,566 B` (`1.67 MiB`) | `1,263,912 B` (`1.21 MiB`) |
| `PT_LOAD` File Image (`p_filesz` sum) | `167,936 B` | `118,784 B` |
| `PT_LOAD` Static RAM Footprint (`p_memsz` sum) | `1,757,184 B` (`1.68 MiB`) | `1,265,664 B` (`1.21 MiB`) |

### 3.2 Host-Native Core Microbenchmarks (`-O2 -gnato -gnata`, Linux `x86_64`)
| Operation | Throughput / Mean | `p50` | `p95` | `p99` | `p99.9` |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `NakedBus` `Bus_Send` + `Bus_Recv` (`128 B` msg pair) | `106,116 msgs/s` (`9,424 ns`) | `9,293 ns` | `9,527 ns` | `11,863 ns` | `28,549 ns` |
| `Build_Cell_S2_Table` (256-frame Stage-2 L2 build) | `53.90 us` | `54.18 us` | `56.61 us` | `59.57 us` | `62.45 us` |
| State-Machine Restart + Scrub + Reload + Epoch Drain | `34.52 us` | `34.16 us` | `35.77 us` | `39.34 us` | `59.69 us` |
| `Execute_Signed_Control_Frame` (Ed25519 `SPARKNaCl`) | `17.72 ms` | `17.51 ms` | `18.99 ms` | `20.51 ms` | `29.65 ms` |

### 3.3 Unmocked 4-Core QEMU TCG Emulation Benchmarks (`N = 40` cycles per architecture)
> **Measurement Distinction:** All measurements below are end-to-end serial-control-plane measurements inside **4-core software-emulated QEMU 10.2.1 TCG** (no host KVM acceleration, because ARM64 EL2 and AMD-V SVM nested world-switches are emulated in software). Ed25519 signature verification (`SPARKNaCl` pure SPARK scalar multiplication) dominates control-command latency under TCG emulation.

| Metric | `ARM64` QEMU TCG (`cortex-a57`, `EL2`) | `x86-64` QEMU TCG (`EPYC,+svm`) |
| :--- | ---: | ---: |
| Boot to `[READY]` Banner | `83.71 ms` | `874.59 ms` (includes SeaBIOS + GRUB2 ISO boot) |
| Cell 1 Heartbeat Hypercalls / sec | `12,213.0 / s` | `27,239.6 / s` |
| Cell 2 Heartbeat + Bus Poll Hypercalls / sec | `6,179.3 / s` | `14,258.0 / s` |
| `NakedBus` Inter-Cell IPC Throughput | `763.9 msgs/s` | `1,701.2 msgs/s` |
| Serial `PING -> +PONG` RTT (`p50 / p95 / p99 / p99.9`) | `0.387 / 0.553 / 0.672 / 0.725 ms` | `0.386 / 0.597 / 0.672 / 0.705 ms` |
| Signed `Begin_Restart` Latency (`p50 / p95 / p99 / p99.9`) | `14.168 / 16.251 / 17.870 / 18.431 ms` | `18.768 / 24.288 / 25.654 / 25.971 ms` |
| Signed `Live_Upgrade_Reload` Latency (`p50 / p95 / p99 / p99.9`) | `36.361 / 45.321 / 75.382 / 85.028 ms` | `51.899 / 63.310 / 77.052 / 81.374 ms` |
| Full Restart + Live Upgrade Cycle (`p50 / p95 / p99 / p99.9`) | `50.632 / 59.947 / 88.885 / 97.417 ms` | `71.023 / 84.349 / 97.785 / 102.952 ms` |

---

## 4. Pre-Existing Failures, Warnings & Security/Verification Defects Identified

Without modifying or hiding any pre-existing behavior, our baseline audit identified the following concrete issues:

1. **Defect B-1 — Multi-Core Guest Execution vs. Cell Restart Concurrency Race (`src/hypervisor/nakedhyper_runtime.adb:148-219, 286-375`):**
   - `AP_Cell_Worker` acquires `HW_Spin_Lock`, checks `H_State.Cells (My_Cell).State = Cell_Running`, releases `HW_Spin_Unlock`, and enters `HW_Run_Guest_Step` without recording any per-core active-execution lease or cell epoch.
   - While Core `k` is actively executing guest code in `EL1h` / `VMRUN`, Core `0` can acquire `HW_Spin_Lock`, run `Begin_Cell_Restart` + `Complete_Cell_Reload_And_Boot`, and call `HW_Scrub_And_Load_Cell_Payload` — scrubbing live guest RAM (`Code_PA`, `Data_PA`) and overwriting `Cell_Ctx (k)` / `Cell_VMCB (k)` / `Cell_GPRs (k)` concurrently with hardware world-switch execution!
   - Furthermore, once Core `0` transitions the cell back to `Cell_Running` (at `Epoch + 1`), Core `k`'s stale exit from `Epoch` re-acquires `HW_Spin_Lock`, sees `State = Cell_Running`, and applies a stale hypercall or `Trap_Cell_Fault` against the newly restarted `Epoch + 1` cell!
2. **Defect B-2 — Incomplete Physical Memory Scrubbing (`src/arch/aarch64/nakedhyper_hw.adb:299-306`, `src/arch/x86_64/nakedhyper_hw.adb:282-287`):**
   - Each cell owns two `2 MiB` (`2,097,152 B`) frames (`Code_Frame` and `Data_Frame`), mapped in full by `Build_Cell_S2_Table`.
   - Despite comments stating `and full 2 MiB on cold boot`, both backends scrub only `65,536 B` (`64 KiB`), leaving `2,031,616 B` (`1,984 KiB`) unscrubbed on every cold boot and restart.
   - On `x86-64`, `HW_Scrub_And_Load_Cell_Payload` places guest `%rsp` at `Data_PA + 16#001F_B000#` (`~1.98 MiB` into `Data_Frame`), meaning the guest stack was **never scrubbed** across restarts!
3. **Defect B-3 — Lifecycle State Transition Precedes Physical Scrubbing & Unchecked `Entry_PA` (`src/hypervisor/nakedhyper_runtime.adb:337-357`, `src/core/nakedhyper_control.adb:100-107`):**
   - `Execute_Signed_Control_Frame` executes `Mark_Cell_Frames_Scrubbed` and `Complete_Cell_Reload_And_Boot` (transitioning the cell to `Cell_Running`) *before* `HW_Scrub_And_Load_Cell_Payload` actually scrubs physical RAM or copies the guest image.
   - Additionally, `Entry_PA` in `Op_Complete_Reload` is taken from bytes `4..11` of the control command (not covered by `Cell_Manifest` and not validated to lie within the cell's `Perm_RX` `Code_Frame`).
4. **Defect B-4 — Embedded Ed25519 Private Seed & Unconditional Unsigned Dev Commands (`src/hypervisor/nakedhyper_runtime.adb:13-17, 383-395`):**
   - `Provider_Seed` (the 32-byte Ed25519 *secret signing seed*) is embedded directly inside the hypervisor runtime binary to derive `Provider_PK` at boot, exposing the root signing key inside the hypervisor image. Only the 32-byte pinned public key `Provider_PK` belongs in the hypervisor TCB.
   - Plaintext unsigned `INJECT_FAULT 1` and `POWEROFF` commands are unconditionally accepted over UART without compile-time production gating or Ed25519 authorization.
5. **Defect B-5 — Global `-gnatp` Check Suppression & ARM64 EL2 `Last_Chance_Handler` Conduit Bug:**
   - `boot/nakedhyper_x86_64.gpr:32` and `boot/nakedhyper_aarch64.gpr:28` compile all hypervisor units with `-gnatp`, suppressing all Ada runtime checks even in unverified runtime and hardware packages.
   - `vendor/nakedcore/runtime_aarch64/adainclude/last_chance_handler.adb:63` invokes PSCI `SYSTEM_OFF` using `hvc #0` (appropriate for EL1 kernels, not EL2 hypervisors where PSCI uses `smc #0` and `hvc #0` at EL2 causes a synchronous exception to `.Lel2_fatal`).
6. **Defect B-6 — Implicit SPARK Exclusion of Hypervisor Runtime & Hardware Packages:**
   - `src/hypervisor/nakedhyper_runtime.ads/.adb`, `src/arch/nakedhyper_hw.ads`, `src/arch/aarch64/nakedhyper_hw.adb`, `src/arch/x86_64/nakedhyper_hw.adb`, and `boot/nakedhyper_main.adb` carry neither `SPARK_Mode (On)` nor `SPARK_Mode (Off)`; they are silently omitted from GNATprove solely because `nakedhyper_spark.gpr` restricts `Source_Dirs` to `../../src/core`.
7. **Defect B-7 — Pre-Existing GNATprove Flow & Compiler Warnings + `Boot_Configured_Cell` Sequence Check:**
   - GNATprove emits `18` flow warnings (`3` unused `St` outputs in `NakedHyper_Lifecycle.Configure_Static_Cell`, `5` unused initializations in `NakedHyper_Control.Execute_Signed_Control_Frame`, `10` unused initializations/outputs in `NakedHyper_Crypto`).
   - Host GNAT emits `15` warnings on `Unreferenced` pragmas for ghost parameters referenced in postconditions of `NakedHyper_Partitions`.
   - `Boot_Configured_Cell` (`nakedhyper_lifecycle.adb:62-91`) accepts arbitrary `Build_Seq` without enforcing `Build_Seq > Installed_Seq`.

---

## 5. Complete Baseline Source Line & TCB Construct Inventory

> **Executable LOC (ELOC) Definition:** Non-blank, non-comment source lines (excluding `--` lines in Ada and `/* ... */`, `//`, `#`, `;` pure comment lines in Assembly).

### 5.1 NakedHyper Own Source Files (`src/` + `boot/` + `tools/` + `tests/`)
| Category | File Count | Total Lines | Executable LOC (ELOC) |
| :--- | ---: | ---: | ---: |
| **Verified Hypervisor Ada (`src/core/*.ads` + `*.adb`, `SPARK_Mode => On`, in GNATprove)** | `16` | `2,317` | **`2,001`** (`917` spec + `1,084` body) |
| **Contract-Only Hardware Interface (`src/arch/nakedhyper_hw.ads`, currently unannotated)** | `1` | `73` | **`55`** |
| **Unverified Hypervisor Runtime & Entry Ada (`src/hypervisor/*` + `boot/nakedhyper_main.adb`)** | `3` | `514` | **`455`** (`4` spec + `451` body) |
| **Unverified Architecture Backend Ada (`src/arch/aarch64/nakedhyper_hw.adb` + `x86_64/nakedhyper_hw.adb`)** | `2` | `769` | **`652`** (`322` ARM64 + `330` x86-64) |
| **Total Unverified Hypervisor Ada (`src/hypervisor` + `src/arch` + `boot`)** | **`6`** | **`1,356`** | **`1,162`** (`785` on ARM64 build, `793` on x86-64 build) |
| **Hypervisor Privilege Assembly (`el2_boot.S` + `svm_lowlevel.S`)** | `2` | `619` | **`464`** (`378` ARM64 + `86` x86-64) |
| **Embedded Guest Cell Demo Payloads (`guest_cells_arm64.S` + `guest_cells_x86.S`, `.rodata` EL1/Guest)** | `2` | `229` | **`171`** (`91` ARM64 + `80` x86-64) |
| **Host Tooling & Test Suite Ada (`tools/nakedhyper_ctl.adb` + `tests/test_nakedhyper_suite.adb`)** | `2` | `510` | **`424`** (`140` CLI + `284` tests) |
| **TLA+ Specifications & Configs (`verification/tla/*.tla`, `*.cfg`)** | `6` | `383` | **`311`** |
| **Build, CI & QEMU Scripts (`tools/*.sh`, `tools/*.py`, `*.gpr`)** | `9` | `601` | **`474`** |

### 5.2 External Dependencies Linked into Bare-Metal Images
| Dependency | Scope | File Count | Executable LOC (ELOC) | Verification Status at Baseline |
| :--- | :--- | ---: | ---: | :--- |
| `SPARKNaCl 4.0.1` (`crypto/sparknacl`) | Freestanding Ed25519 & SHA-256 | `43` (`18 .ads`, `25 .adb`) | `5,004` (`767` spec / `4,237` body) | Upstream SPARK-proved library; `33/43` files `SPARK_Mode (On)` + `10` volatile-sanitize leaf bodies (`59` ELOC); treated as `Externally_Built` contract interface by `nakedhyper_spark.gpr`. |
| `NakedCore` Freestanding RTS (`x86_64`) | `vendor/nakedcore/runtime/adainclude` | `17` | `764` | Unverified freestanding GNAT RTS (`system.ads`, `s-secsta`, `last_chance_handler`, `gnat_mem_builtins`, `s-stoele`). |
| `NakedCore` Freestanding RTS (`aarch64`) | `vendor/nakedcore/runtime_aarch64/adainclude` | `17` | `755` | Unverified freestanding GNAT RTS. |
| `NakedCore` x86-64 Boot/SMP/UART (`x86_64` only) | `vendor/nakedcore/src/{core,boot,cpu,arch/x86_64,drivers/serial}` | `17` Ada + `1` Asm | `2,064` Ada + `444` Asm (`boot_entry.S`) | `8` specs `SPARK_Mode (On)` (`213` ELOC contract interfaces); `9` arch/driver/CPU files explicitly `SPARK_Mode (Off)` (`1,851` ELOC) + `444` ELOC x86-64 boot/SMP assembly. (Not linked on ARM64.) |

### 5.3 Mandatory Baseline TCB Construct Inventory
| Construct Category | Baseline Occurrences in `NakedHyper` (`src/` + `boot/`) | Baseline Occurrences in Linked `NakedCore` (`x86_64` + RTS) |
| :--- | :--- | :--- |
| **1. Explicitly `SPARK_Mode => Off`** | **`0` files** in `NakedHyper` (all unverified files omitted `SPARK_Mode` entirely!) | **`10` files** in linked `NakedCore` (`nakedcore-cpu.ads` private part & `.adb`, `nakedcore-boot.adb`, `nakedcore-drivers-serial.adb`, `nakedcore-arch-active_platform.ads/.adb`, `nakedcore-arch-x86_64-io.ads/.adb`, `nakedcore-arch-x86_64-platform.ads/.adb`). |
| **2. Implicitly outside SPARK analysis** | **`6` files (`1,162` ELOC):** `nakedhyper_runtime.ads` (`4`), `nakedhyper_runtime.adb` (`446`), `nakedhyper_hw.ads` (`55`), `aarch64/nakedhyper_hw.adb` (`322`), `x86_64/nakedhyper_hw.adb` (`330`), `boot/nakedhyper_main.adb` (`5`). | `17` RTS files per arch + `10` `sparknacl-sanitize*.adb` bodies (`59` ELOC). |
| **3. Excluded from `nakedhyper_spark.gpr`** | `src/hypervisor`, `src/arch`, `src/arch/aarch64`, `src/arch/x86_64`, `boot` (only `../../src/core` was included). | All `vendor/nakedcore` and `crypto/sparknacl` bodies (`sparknacl` referenced via `Externally_Built => "true"`). |
| **4. Implemented in Assembly (`.S` + inline `Asm`)** | `el2_boot.S` (`378` ELOC: `_start`, `_start_el2_bsp`, `_el2_ap_entry`, `.Lenable_el2_mmu`, `nh_arm64_current_el`, `nh_arm64_smc`, `nh_arm64_icache_sync`, `nh_arm64_spin_lock`, `nh_arm64_spin_unlock`, `nh_arm64_atomic_load_64`, `nh_arm64_atomic_store_64`, `nh_el2_run_guest`, `vector_table_el2`/`.Lel2_lower_sync`), `svm_lowlevel.S` (`86` ELOC: `nh_x86_has_svm_npt`, `nh_x86_svm_enable_core`, `nh_x86_svm_vmrun`), guest payloads `guest_cells_arm64.S` (`91` ELOC) & `guest_cells_x86.S` (`80` ELOC), plus **`7` inline `Asm` blocks** in `aarch64/nakedhyper_hw.adb` (`wfi`, `mrs cntpct_el0`, `mrs cntfrq_el0`, `yield`, `dsb ish`). | `vendor/nakedcore/src/arch/x86_64/boot_entry.S` (`444` ELOC: `_pvh_start`, `_start`, `long_mode_entry_64`, `nc_lock_trampoline_ro_nx`, `ap_trampoline_start`, `isr_vec_0..31`, `isr_lapic_timer`, `isr_ipi_wakeup`, `isr_spurious_apic`), plus `24` inline `Asm` blocks in `nakedcore-arch-x86_64-io.adb` and `5` in `last_chance_handler.adb`. |
| **5. Imported / Exported routines & external symbols** | **`20` `Import` declarations + `1` `Export`:** `aarch64/nakedhyper_hw.adb` has `8` imported asm functions (`nh_arm64_*`, `nh_el2_run_guest`), `5` imported linker/payload symbols (`_el2_ap_entry`, `nh_guest_arm64_v1/v2_*`), `2` volatile `Import` memory overlays (`Read_Reg32`, `Write_Reg32`), `3` RAM overlays (`Src`, `Dst`, `Mem`), and `1` C `Export` (`nh_aarch64_ap_entry`); `x86_64/nakedhyper_hw.adb` has `3` imported asm functions (`nh_x86_*`), `4` imported payload symbols (`nh_guest_x86_v1/v2_*`), `4` VMCB overlays, `3` guest PT overlays, and `3` RAM overlays. | `17` imported linker/asm symbols in `nakedcore-arch-x86_64-platform.adb` + `1` `ap_stacks_base` import in `s-secsta.adb` + `Export`s for `last_chance_handler` and `gnat_mem_builtins` (`memcpy`, `memmove`, `memset`, `memcmp`). |
| **6. Raw addresses, memory overlays, volatiles & unchecked conversions** | **`43` address/overlay operations + `15` volatile/atomic annotations + `0` `Ada.Unchecked_Conversion`:** `Cells_Ready` (`pragma Atomic`) in `nakedhyper_runtime.adb`; `PL011` MMIO overlays (`0x0900_0000`), `AP_Online_Flags` (`Volatile_Components`), `To_Address`/`To_Integer` overlays on `Src`, `Dst`, `Mem` (`Scrub_Phys_Range`), `Cell_S2_L1/L2`, `Cell_Ctx` in `aarch64/nakedhyper_hw.adb`; byte-offset `Address` overlays on `Cell_VMCB` (`Write_VMCB_U16/32/64`, `Read_VMCB_U64`), `G_PML4/PDPT/PD` at `Data_PA + 0x1FC000..0x1FE000`, `Src`/`Dst`/`Mem`, `Host_Save_Area`, `Cell_NPT_*` in `x86_64/nakedhyper_hw.adb`. | `Ada.Unchecked_Conversion` present in RTS (`a-unccon.ads`, `s-atacco.adb`), `Mem_Read_8`/`Mem_Write_8` volatile overlays in `nakedcore-arch-x86_64-io.adb`, stack-pointer address probing in `s-secsta.adb` & `Current_Core_ID`. |
| **7. Hardware, compiler, runtime & linker assumptions** | **8 implicit baseline assumptions:** (A1) GCC/GNAT codegen soundness under `-O2 -gnatp`; (A2) Identity mapping (`VA == PA`) of EL2 Stage-1 (`el2_boot.S`) and x86-64 Ring-0 (`boot_entry.S`) so `'Address` equals physical address for `VTTBR_EL2`, `N_CR3`, `VMCB_PA`, `HSAVE_PA`; (A3) Linker script 4 KiB `W^X` segment alignment (`aarch64.ld`, `x86_64.ld`) & non-overlap with guest frames `>= 8` (`>= 16 MiB`); (A4) Static per-core stack bounds (`256/512 KiB` BSP, `32 KiB` AP, `16 KiB` secondary stack) without overflow; (A5) ARMv8-A EL2 `VTTBR_EL2`/`HCR_EL2.VM` and AMD64 `VMRUN`/`NP_ENABLE` hardware Stage-2 MMU enforcement; (A6) Hardware cache/TLB coherence after `dsb ish` + `tlbi vmalls12e1` + `ic ialluis` (ARM64) and `TLB_CONTROL=1` + `mfence` (x86-64); (A7) PSCI (`SMC #0`) and Local APIC (`0xFEE0_0000`) / UART (`0x0900_0000` / `0x3F8`) platform register fidelity; (A8) `SPARKNaCl 4.0.1` cryptographic soundness of Ed25519 and SHA-256. | Documented partially in `vendor/nakedcore/verification/assumptions/TCB_ASSUMPTIONS.md`, not yet formalized in `NakedHyper` hardware boundary contracts. |
