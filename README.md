# NakedHyper

[![NakedHyper Formal, TCB-Minimization & Bare-Metal Hypervisor CI](https://github.com/naughtcrash/nakedhyper/actions/workflows/ci.yml/badge.svg)](https://github.com/naughtcrash/nakedhyper/actions/workflows/ci.yml)

**Formally Verified, Bare-Metal Type-1 Partitioning Separation Hypervisor (`x86-64` & `ARM64`)**  
*No OS. No Dom0. Dedicated cores or deterministic fractional CPU temporal partitioning.*

> [!WARNING]
> **Research Prototype — Not for Production Use.**  
> NakedHyper is an experimental systems and formal-verification research project in the `Naked*` ecosystem (`NakedCore`, `NakedHyper`, `NakedKV`). It has not undergone an external third-party security audit or physical production server silicon burn-in, and still trusts two `SPARK_Mode => Off` hardware bodies (933 ELOC), 624 ELOC of hypervisor assembly (partially machine-checked), the linked NakedCore x86-64 layer and RTS, and the hardware/firmware assumptions in [docs/HARDWARE_TRUST_CONTRACTS.md](docs/HARDWARE_TRUST_CONTRACTS.md). It has been executed only under QEMU, not on physical hardware. Do **not** deploy NakedHyper in safety-critical or production environments.

---

## Overview

**NakedHyper** is a `137–142 KiB` Type-1 separation hypervisor implemented in **SPARK 2014 (Ada 2022)** on top of **[NakedCore](https://github.com/naughtcrash/nakedcore)** (`vendor/nakedcore`) and freestanding **`SPARKNaCl 4.0.1`** cryptography.

Unlike traditional hypervisors (`KVM/QEMU`, `Xen`, `ESXi`) that depend on a multi-million-line Linux `Dom0` host OS, emulate 1980s legacy PC peripherals, and run general-purpose schedulers, **NakedHyper** runs multiple isolated `Naked*` appliances (`NakedKV`, `NakedDNS`, `NakedProxy`, `NakedKMS`, `NakedMQ`, `NakedSQL`) directly on bare metal in two configurable per-core modes:

- **Dedicated Mode (`Core_Dedicated`):** Existing 1-to-1 physical-core pinning with zero periodic timer or context-switching overhead (`dispatches=0`, `preempts=0`, `ctx_ticks=0`, `sched_ticks=0`).
- **Fractional Mode (`Core_Fractional`):** Deterministic temporal partitioning (`0.01` to `1.00` CPU per single-vCPU cell in `0.01` increments, up to 100 cells per core) with fixed-point/integer tick accounting, admission control rejecting overcommitment, hardware-enforced timer preemption (ARM64 `CNTHP_TVAL_EL2` / GICv2 SGI, x86-64 AMD-V `INTERCEPT_INTR` / LAPIC timer), full FP/SIMD/SSE context preservation (`v0–v31` / `FXSAVE64`), strict quota mode by default, and optional work-conserving mode disabled by default. Both modes can operate simultaneously on distinct physical cores.

Example configuration ([configs/example_fractional_mixed.yaml](configs/example_fractional_mixed.yaml), validated via `python3 tools/nakedhyper_cfg.py`):

```yaml
physical_core: 1
scheduling:
  mode: fractional
  period_us: 1000
  cells:
    - name: NakedKV
      cpu: 0.50
    - name: NakedDNS
      cpu: 0.10
    - name: NakedWeb
      cpu: 0.20
  hypervisor_reserve: 0.05
```

See [ADR 001](docs/ADR_001_FRACTIONAL_CPU_ALLOCATION.md), [Formal Spec](docs/FRACTIONAL_CPU_FORMAL_SPEC.md), and [Fractional Benchmark Report](docs/FRACTIONAL_BENCHMARK_REPORT.md).

1. **1-to-1 Physical Core Pinning (`x86-64 AMD-V SVM` & `ARMv8-A EL2`):**
   - Core `0` runs the signed hypervisor control plane; physical cores `1..N` map 1-to-1 to isolated guest cells (`Cell_Owns_Core`, proved strictly disjoint by `Theorem_Disjoint_Core_Pinning`).
2. **Formally Proved Second-Level Hardware MMU (`VTTBR_EL2` Stage-2 & `AMD-V NPT`):**
   - Every hardware second-level page-table entry walked by the CPU (`ARMv8-A EL2` `VTTBR_EL2` and `x86-64` `AMD-V` `N_CR3`) is generated directly inside `100% SPARK_Mode => On` (`NakedHyper_S2MMU.Build_Cell_S2_Table`), proving:
     - **Hypervisor Self-Protection:** Hypervisor-owned frames (`0..7`) are strictly unmapped (`0`) in every guest cell's Stage-2 / NPT table.
     - **Cross-Cell Disjointness:** No physical frame is ever mapped across two distinct cells (`Theorem_Disjoint_Cell_Memory`).
     - **Hardware `W^X` Enforcement:** No Stage-2 / NPT descriptor is ever simultaneously Writable and Executable (`Is_WX_Compliant`).
3. **IOMMU DMA Authorization Policy & Pre-Restart Quiescing (`NakedHyper_IOMMU`):**
   - *Policy model only — no hardware IOMMU (SMMU / AMD-Vi) is programmed yet; see limitation L-2.* Proves DMA transfers are authorized strictly to `Perm_RW` frames owned by the device's assigned cell and proves `All_Cell_Devices_Quiesced` holds whenever a cell stops, faults, or restarts.
4. **`NakedBus` Lock-Free Inter-Cell Shared-Memory IPC (`NakedHyper_Bus`):**
   - Bounded 16-slot unidirectional SPSC rings between co-located cells with immediate slot zeroization on consume and monotonic **`Epoch`** bump on cell restart (`Theorem_Bus_Channel_Isolation`).
5. **Independent Cell Restart, Crash Quarantine & Hitless Stateful Arena Warm-Upgrade (`NakedHyper_Lifecycle`, `NakedHyper_Control`):**
   - Hardware second-level MMU faults (`VMEXIT_NPF = 0x400` on `x86-64`, `ESR_EL2.EC = 0x24/0x20` on `ARM64`) trap and quarantine **only** the offending cell while sibling cells continue executing on their physical cores with zero interruption.
   - Supports **Ed25519-signed** (`SPARKNaCl 4.0.1`) control commands with 64-bit monotonic anti-replay nonces, **SHA-256 + Ed25519 cell image manifests with `Build_Seq > Installed_Seq` anti-rollback**, and **Persistent In-Memory Arena preservation** across live `v1 -> v2` cell code upgrades.

---

## Verification Status (what is proved, checked, tested, assumed)

| Evidence | Scope | Result |
|---|---|---|
| **Proved (GNATprove 14.1.1, Z3 + cvc5 + Alt-Ergo, level 2)** | 16 units incl. `nakedhyper_sched`, `nakedhyper_hw_policy`, `nakedhyper_arch_spec`, `nakedhyper_hw.ads`, `nakedhyper_runtime_core`, `nakedhyper_runtime`. **Both** `production` and `diagnostic` profiles | 1,834 / 1,834 VCs (535 flow, 1,299 proved), 0 unproved, 0 justified, 0 `pragma Assume`. 12/12 specification mutants caught with clean control proofs |
| **Machine-checked assembly (SMT over disassembled objects)** | `nh_x86_svm_vmrun`, `nh_el2_run_guest`, EL2 sync/IRQ preemption vectors, preemption timers & FP/SIMD/FXSAVE ctx (instruction-level + semantic models) | 8 theorems `unsat`, 3 sabotage mutants `sat`. VMRUN/ERET treated as havoc; see [docs/ASSEMBLY_VERIFICATION_REPORT.md](docs/ASSEMBLY_VERIFICATION_REPORT.md) |
| **Model-checked (TLC)** | `SpatialIsolation`, `CellLifecycleAndRestart`, `NakedBusIPC`, `MultiCoreRestartAndExecution`, `TemporalPartitioningAndPreemption` | 2,560,503 states generated (226,118 distinct), 0 violations, safety + liveness under documented fairness |
| **Tested** | Host suite (23,899 assertions) + fractional scheduler suite (2,925 assertions); QEMU ARM64 EL2 + x86-64 AMD-V dedicated & fractional A/B/C scenarios (incl. `100 × 0.01` density, non-cooperative IRQ-masked guests, live restart & Stage-2 fault containment) | All pass |
| **Assumed** | Hardware Stage-2/NPT enforcement, identity map, lock atomicity & memory ordering, timer delivery latency, cache/TLB maintenance, PSCI/platform, compiler/RTS, SPARKNaCl, stack bounds | [docs/HARDWARE_TRUST_CONTRACTS.md](docs/HARDWARE_TRUST_CONTRACTS.md) |
| **Unverified (trusted, ratcheted by `tcb-minimization`)** | `src/arch/{aarch64,x86_64}/nakedhyper_hw.adb` (933 ELOC), `el2_boot.S` + `svm_lowlevel.S` (624 ELOC), NakedCore x86-64 layer + RTS (3,838 Ada / 482 asm ELOC); **8,265** verified Ada ELOC | Budget: [verification/tcb_budget.json](verification/tcb_budget.json) |

Known residual limitations: no hardware IOMMU (L-2); physical silicon timing validation & Linux KVM/Firecracker comparison remain pending hardware access (L-4); QEMU TCG software timer delivery exhibits ~1–3 ms jitter (see [docs/FRACTIONAL_BENCHMARK_REPORT.md](docs/FRACTIONAL_BENCHMARK_REPORT.md)).

### CI gates (`./tools/ci_verify_all.sh`, `.github/workflows/ci.yml`)

1. RTS build
2. GNATprove (16 units, both profiles) + mutation tests
3. TLC (5 specs)
4. Host suite + fractional scheduler suite
5. Bare-metal build + W^X / key audit
6. Assembly ISA proofs
7. **`tcb-minimization`** gate + self-test
8. QEMU ARM64
9. QEMU x86-64

---

## Repository Structure

```text
NakedHyper/
├── vendor/nakedcore/     # NakedCore freestanding x86-64 & ARM64 SMP runtimes, x86 boot & ELF auditor
├── src/
│   ├── core/             # SPARK separation kernel (proved):
│   │   ├── nakedhyper_types.*       # Bounded capacities, W^X Mem_Perm, zeroization, constant-time eq
│   │   ├── nakedhyper_partitions.*  # Exclusive core pinning, disjoint RAM frames & Ghost theorems
│   │   ├── nakedhyper_s2mmu.*       # Verified ARM64 VTTBR_EL2 Stage-2 & x86-64 AMD-V NPT table builder
│   │   ├── nakedhyper_iommu.*       # Exclusive device ownership, DMA bounds & atomic DMA quiescing
│   │   ├── nakedhyper_bus.*         # NakedBus SPSC inter-cell rings, slot scrubbing & epoch isolation
│   │   ├── nakedhyper_crypto.*      # Ed25519 signed control commands & anti-rollback cell manifests
│   │   ├── nakedhyper_lifecycle.*   # Cell state machine, fault quarantine & hitless arena warm-upgrade
│   │   └── nakedhyper_control.*     # Verified signed binary control-plane command dispatcher
│   ├── config/           # Compile-time production / diagnostic capability profiles
│   ├── hypervisor/       # Verified runtime (nakedhyper_runtime, nakedhyper_runtime_core)
│   └── arch/             # nakedhyper_arch_spec (verified HW data construction), nakedhyper_hw.ads (HW contracts)
│       ├── aarch64/      # Bare-metal ARMv8-A EL2 W^X boot, VBAR_EL2 world-switch & EL1 guest payloads
│       └── x86_64/       # Bare-metal x86-64 AMD-V SVM VMRUN/VMCB backend & 64-bit guest payloads
├── crypto/sparknacl/     # Pure SPARK freestanding cryptography (SPARKNaCl 4.0.1, BSD-2-Clause)
├── boot/                 # Bare-metal x86_64 & aarch64 GPR projects and kernel main entry
├── verification/
│   ├── spark/            # GNATprove project + specification mutation tests
│   ├── tla/              # 4 TLA+ models (+ MultiCoreRestartAndExecution)
│   ├── asm/              # Machine-code ISA proofs (SMT-LIB2) over compiled objects
│   └── tcb_budget.json   # Reviewed trusted-boundary budget enforced by tcb-minimization
├── tests/                # Host unit / property / fuzz / race / fault-injection suite
├── tools/                # Ed25519 control/manifest CLI, multi-arch bare-metal builder, QEMU, benchmarks, tcb-minimization gate & 9-gate CI
└── docs/                 # Proof Report, Trusted Computing Base (TCB) & Threat Model
```

---

## Quick Start & Reproducible Verification

### 1. Clone with `NakedCore` Submodule
```bash
git clone --recurse-submodules https://github.com/naughtcrash/nakedhyper.git
cd nakedhyper
```

### 2. Run All 9 Mandatory CI Gates
```bash
./tools/ci_verify_all.sh
```

### 3. Run Formal Verification Independently (`GNATprove` & `TLC`)
```bash
gprbuild -p -P verification/spark/sparknacl_build.gpr -j0
gnatprove -P verification/spark/nakedhyper_spark.gpr -XNAKEDHYPER_PROFILE=production -j0 --report=statistics
gnatprove -P verification/spark/nakedhyper_spark.gpr -XNAKEDHYPER_PROFILE=diagnostic -j0 --report=statistics
python3 verification/spark/test_proof_mutations.py
python3 tools/tcb_minimization_gate.py

cd verification/tla
for s in SpatialIsolation CellLifecycleAndRestart NakedBusIPC MultiCoreRestartAndExecution; do
  java -cp ~/tla-cache/tla2tools.jar tlc2.TLC -workers auto -cleanup -config $s.cfg $s.tla
done
```

### 4. Build & Boot Unmocked 4-Core `ARM64 EL2` & `x86-64 AMD-V SVM` Bare-Metal Suites
```bash
./tools/build_baremetal.sh
python3 ./verification/asm/verify_assembly_isa.py
python3 ./tools/test_baremetal_hypervisor.py aarch64
python3 ./tools/test_baremetal_hypervisor.py x86_64
```
