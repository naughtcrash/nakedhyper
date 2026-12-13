# NakedHyper

[![NakedHyper 7-Gate Formal & Bare-Metal Hypervisor CI](https://github.com/naughtcrash/nakedhyper/actions/workflows/ci.yml/badge.svg)](https://github.com/naughtcrash/nakedhyper/actions/workflows/ci.yml)

**Formally Verified, Bare-Metal Type-1 Static Partitioning Separation Hypervisor (`x86-64` & `ARM64`)**  
*No OS. No Dom0. Just silicon isolation.*

> [!WARNING]
> **Research Prototype — Not for Production Use.**  
> NakedHyper is an experimental systems and formal-verification research project in the `Naked*` ecosystem (`NakedCore`, `NakedHyper`, `NakedKV`). It has not undergone an external third-party security audit or physical production server silicon burn-in, and includes minimal `SPARK_Mode => Off` assembly and hardware register components (`EL2` / `SVM` world-switch) in its Trusted Computing Base. Do **not** deploy NakedHyper in safety-critical or production environments.

---

## Overview

**NakedHyper** is a `135–187 KiB` Type-1 static partitioning separation hypervisor implemented in **SPARK 2014 (Ada 2022)** on top of **[NakedCore](https://github.com/naughtcrash/nakedcore)** (`vendor/nakedcore`) and freestanding **`SPARKNaCl 4.0.1`** cryptography.

Unlike traditional hypervisors (`KVM/QEMU`, `Xen`, `ESXi`) that depend on a multi-million-line Linux `Dom0` host OS, emulate 1980s legacy PC peripherals, and time-slice overcommitted virtual CPUs, **NakedHyper** is purpose-built to run multiple isolated `Naked*` appliances (`NakedKV`, `NakedDNS`, `NakedProxy`, `NakedKMS`, `NakedMQ`, `NakedSQL`) simultaneously on a single physical machine **with zero Linux, zero vCPU time-slicing jitter, hardware-enforced second-level MMU isolation, and independent `<10 ms` per-module restart & live hot-upgrades**:

1. **1-to-1 Physical Core Pinning (`x86-64 AMD-V SVM` & `ARMv8-A EL2`):**
   - Core `0` runs the signed hypervisor control plane; physical cores `1..N` map 1-to-1 to isolated guest cells (`Cell_Owns_Core`, proved strictly disjoint by `Theorem_Disjoint_Core_Pinning`).
2. **Formally Proved Second-Level Hardware MMU (`VTTBR_EL2` Stage-2 & `AMD-V NPT`):**
   - Every hardware second-level page-table entry walked by the CPU (`ARMv8-A EL2` `VTTBR_EL2` and `x86-64` `AMD-V` `N_CR3`) is generated directly inside `100% SPARK_Mode => On` (`NakedHyper_S2MMU.Build_Cell_S2_Table`), proving:
     - **Hypervisor Self-Protection:** Hypervisor-owned frames (`0..7`) are strictly unmapped (`0`) in every guest cell's Stage-2 / NPT table.
     - **Cross-Cell Disjointness:** No physical frame is ever mapped across two distinct cells (`Theorem_Disjoint_Cell_Memory`).
     - **Hardware `W^X` Enforcement:** No Stage-2 / NPT descriptor is ever simultaneously Writable and Executable (`Is_WX_Compliant`).
3. **IOMMU DMA Authorization & Atomic Pre-Restart Quiescing (`NakedHyper_IOMMU`):**
   - Proves DMA transfers are authorized strictly to `Perm_RW` frames owned by the device's assigned cell and proves `All_Cell_Devices_Quiesced` holds whenever a cell stops, faults, or restarts.
4. **`NakedBus` Lock-Free Inter-Cell Shared-Memory IPC (`NakedHyper_Bus`):**
   - Bounded 16-slot unidirectional SPSC rings between co-located cells with immediate slot zeroization on consume and monotonic **`Epoch`** bump on cell restart (`Theorem_Bus_Channel_Isolation`).
5. **Independent `<10 ms` Cell Restart, Crash Quarantine & Hitless Stateful Arena Warm-Upgrade (`NakedHyper_Lifecycle`, `NakedHyper_Control`):**
   - Hardware second-level MMU faults (`VMEXIT_NPF = 0x400` on `x86-64`, `ESR_EL2.EC = 0x24/0x20` on `ARM64`) trap and quarantine **only** the offending cell while sibling cells continue executing on their physical cores with zero interruption.
   - Supports **Ed25519-signed** (`SPARKNaCl 4.0.1`) control commands with 64-bit monotonic anti-replay nonces, **SHA-256 + Ed25519 cell image manifests with `Build_Seq > Installed_Seq` anti-rollback**, and **Persistent In-Memory Arena preservation** across live `v1 -> v2` cell code upgrades.

---

## Formal Verification & Empirical Quality Gates (7 Mandatory CI Gates)

| Gate | Tool / Target | Scope & Verified Result |
| :---: | :--- | :--- |
| **1** | `NakedCore` Freestanding SMP RTS | Zero-heap `x86_64-elf` & `aarch64-elf` runtimes with per-core zeroized static secondary stacks. |
| **2** | **`GNATprove` (`Z3` + `cvc5` + `Alt-Ergo`)** | **8 `SPARK_Mode => On` separation kernel units (`66` subprograms/packages): `380 / 380` VCs proved (`100%`, `0` unproved, `0` justified, `0` `pragma Assume`).** |
| **3** | **`TLA+` / `TLC` Model Checker** | **3 specifications (`SpatialIsolation.tla`, `CellLifecycleAndRestart.tla`, `NakedBusIPC.tla`): `256,323` states generated, `0` errors** (including temporal liveness `FaultedCellsEventuallyRecover`). |
| **4** | **Host Unit, Property & Fuzz Suite** | **`15,100 / 15,100` assertions passed** (`5,000` randomized state-machine transitions + `2,000` adversarial fuzzed control frames + crypto tamper/replay/rollback checks). |
| **5** | **Zero-OS `W^X` ELF64 Audit & Signing** | `x86-64` (`187 KiB` Multiboot2+PVH `nakedhyper.elf`) & `ARM64` (`135 KiB` `EL2` `nakedhyper.elf`): strict 3-segment `W^X`, zero OS syscalls, Ed25519-signed `.manifest`. |
| **6** | **Bare-Metal `ARM64 EL2` QEMU Suite** | 4-core `Cortex-A57` (`-M virt,virtualization=on`): boots in `EL2`, enforces `VTTBR_EL2` Stage-2 MMU, traps cross-cell read at `0x41400000` while Cell 2 runs uninterrupted, verifies Ed25519 anti-replay/rollback, and performs `<10 ms` hitless `V1 -> V2` live upgrade preserving Cell 1's RAM arena. |
| **7** | **Bare-Metal `x86-64 AMD-V SVM` QEMU Suite** | 4-core `AMD EPYC` (`-cpu EPYC,+svm`): boots in Ring 0, runs concurrent 64-bit guest cells via `VMRUN` + `NPT` (`N_CR3`), traps cross-cell read (`VMEXIT_NPF = 0x400` at `0x01400000`) while Cell 2 runs uninterrupted, and performs Ed25519-signed hitless `V1 -> V2` live upgrade. |

---

## Repository Structure

```text
NakedHyper/
├── vendor/nakedcore/     # NakedCore freestanding x86-64 & ARM64 SMP runtimes, x86 boot & ELF auditor
├── src/
│   ├── core/             # 100% SPARK_Mode => On separation kernel (8 units, 380/380 VCs proved):
│   │   ├── nakedhyper_types.*       # Bounded capacities, W^X Mem_Perm, zeroization, constant-time eq
│   │   ├── nakedhyper_partitions.*  # Exclusive core pinning, disjoint RAM frames & Ghost theorems
│   │   ├── nakedhyper_s2mmu.*       # Verified ARM64 VTTBR_EL2 Stage-2 & x86-64 AMD-V NPT table builder
│   │   ├── nakedhyper_iommu.*       # Exclusive device ownership, DMA bounds & atomic DMA quiescing
│   │   ├── nakedhyper_bus.*         # NakedBus SPSC inter-cell rings, slot scrubbing & epoch isolation
│   │   ├── nakedhyper_crypto.*      # Ed25519 signed control commands & anti-rollback cell manifests
│   │   ├── nakedhyper_lifecycle.*   # Cell state machine, fault quarantine & hitless arena warm-upgrade
│   │   └── nakedhyper_control.*     # Verified signed binary control-plane command dispatcher
│   ├── hypervisor/       # Portable multi-core bare-metal hypervisor runtime & serial control plane
│   └── arch/
│       ├── aarch64/      # Bare-metal ARMv8-A EL2 W^X boot, VBAR_EL2 world-switch & EL1 guest payloads
│       └── x86_64/       # Bare-metal x86-64 AMD-V SVM VMRUN/VMCB backend & 64-bit guest payloads
├── crypto/sparknacl/     # Pure SPARK freestanding cryptography (SPARKNaCl 4.0.1, BSD-2-Clause)
├── boot/                 # Bare-metal x86_64 & aarch64 GPR projects and kernel main entry
├── verification/
│   ├── spark/            # GNATprove formal verification projects (380/380 VCs, 0 unproved)
│   └── tla/              # 3 TLA+ system models (SpatialIsolation, CellLifecycleAndRestart, NakedBusIPC)
├── tests/                # 15,100-assertion host unit, property-based, fuzz & tamper test suite
├── tools/                # Ed25519 control/manifest CLI, multi-arch bare-metal builder, QEMU & 7-gate CI
└── docs/                 # Proof Report, Trusted Computing Base (TCB) & Threat Model
```

---

## Quick Start & Reproducible Verification

### 1. Clone with `NakedCore` Submodule
```bash
git clone --recurse-submodules https://github.com/naughtcrash/nakedhyper.git
cd nakedhyper
```

### 2. Run All 7 Mandatory CI Quality Gates
```bash
./tools/ci_verify_all.sh
```

### 3. Run Formal Verification Independently (`GNATprove` & `TLC`)
```bash
gprbuild -p -P verification/spark/sparknacl_build.gpr -j0
gnatprove -P verification/spark/nakedhyper_spark.gpr -j4 --report=statistics

cd verification/tla
java -XX:+UseParallelGC -cp ~/Downloads/tla2tools.jar tlc2.TLC -workers 4 -cleanup SpatialIsolation.tla
java -XX:+UseParallelGC -cp ~/Downloads/tla2tools.jar tlc2.TLC -workers 4 -cleanup CellLifecycleAndRestart.tla
java -XX:+UseParallelGC -cp ~/Downloads/tla2tools.jar tlc2.TLC -workers 4 -cleanup NakedBusIPC.tla
```

### 4. Build & Boot Unmocked 4-Core `ARM64 EL2` & `x86-64 AMD-V SVM` Bare-Metal Suites
```bash
./tools/build_baremetal.sh
python3 ./tools/test_baremetal_hypervisor.py aarch64
python3 ./tools/test_baremetal_hypervisor.py x86_64
```
