# NakedHyper — Hardware Trust Contracts

This document specifies the boundary between **verified** SPARK code and the **unverified** hardware primitives that remain in the trusted computing base (TCB). For every primitive it separates:

- **Caller obligations (PROVED):** `Pre` conditions that GNATprove has proved hold at every call site in the verified runtime (`NakedHyper_Runtime`, `NakedHyper_Runtime_Core`, `NakedHyper_Main`). These are discharged in `verification/spark/nakedhyper_spark.gpr`: 1,041 / 1,041 VCs, 0 unproved, 0 justified, 0 `pragma Assume`, in both the `production` and `diagnostic` profiles.
- **Implementation obligations (ASSUMED):** `Post`, `Global` and `Depends` contracts, and the informal effect descriptions, that the `SPARK_Mode (Off)` bodies in `src/arch/{aarch64,x86_64}/nakedhyper_hw.adb` and the assembly in `el2_boot.S` / `svm_lowlevel.S` must satisfy. GNATprove **does not** check these bodies. They are trusted, and partially covered by machine-code ISA proofs (see [ASSEMBLY_VERIFICATION_REPORT.md](ASSEMBLY_VERIFICATION_REPORT.md)) and QEMU tests.

The contract source of truth is [src/arch/nakedhyper_hw.ads](../src/arch/nakedhyper_hw.ads) (`pragma SPARK_Mode (On)`, 15 operational subprograms plus 6 ghost queries).

## 1. Abstract state

| Abstract state | Represents | Modified by |
|---|---|---|
| `HW_Platform_State` | Boot publication flag, AP wake-up, timers, firmware conduit | `HW_Init_Platform`, `HW_Publish_Boot_Ready`, `HW_Pause` |
| `HW_Lock_State` | Global hypervisor spinlock word | `HW_Spin_Lock`, `HW_Spin_Unlock` |
| `HW_Serial_State` | UART FIFO (PL011 `0x0900_0000` / COM1 `0x3F8`) | `Serial_*` |
| `HW_MMU_State` | Per-cell Stage-2 / NPT tables and `VTTBR_EL2` / `N_CR3` values | `HW_Install_Cell_S2_Table` |
| `HW_Guest_Mem_State` | Physical contents of cell `Code_Frame` / `Data_Frame` | `HW_Scrub_And_Load_Cell_Payload`, `HW_Run_Guest_Step` |
| `HW_Guest_Ctx_State` | Per-cell ARM64 39-slot context / x86 VMCB + 16 GPR block | `HW_Install_Cell_S2_Table`, `HW_Scrub_And_Load_Cell_Payload`, `HW_Run_Guest_Step` |

Ghost queries: `Ghost_Lock_Held`, `Ghost_Boot_Published`, `Ghost_S2_Installed (Cell)` and `Ghost_Payload_Loaded (Cell)` let callers prove ordering obligations: install and load before publishing, lock held around shared-state mutation, no world switch before boot publication.

> [!IMPORTANT]
> SPARK analyses each core's code sequentially. `Ghost_Lock_Held` is therefore a *per-thread view* of lock ownership. Mutual exclusion **between** cores is an implementation assumption about `ldaxr`/`stlxr` (ARM64) and `xchgb` (x86-64). The multi-core lease/epoch protocol built on that lock is model-checked in TLA+ (`MultiCoreRestartAndExecution.tla`), not proved in SPARK.

## 2. Primitive contracts

| Primitive | Caller obligation (PROVED) | Implementation obligation (ASSUMED) | Memory it may touch | Failure / termination |
|---|---|---|---|---|
| `HW_Init_Platform` | — | `Online_Cores in 1 .. Max_Cores`; boot not yet published; lock free. Verifies `CurrentEL = 2` / SVM+NPT via CPUID, wakes APs (PSCI `SMC #0` / LAPIC INIT-SIPI), enables `EFER.SVME` and `VM_HSAVE_PA` per core. | Hypervisor-owned `.bss` only (HSAVE pages, AP stacks) | Bounded 500 ms AP wait; returns `Virt_Supported = False` and the verified runtime calls `HW_Poweroff` (fail-closed) |
| `HW_Publish_Boot_Ready` | Lock not held; S2 installed and payload loaded for cells 1 and 2 | `Ghost_Boot_Published`; **release** semantics (`stlr` on ARM64; `lock xadd` on x86-64) so all prior table/context writes are visible to APs | One 64-bit flag | Terminates |
| `HW_Is_Boot_Ready` | — | If it returns `True`, publication happened-before (acquire: `ldar` / locked load) and the install/load ghosts hold | Read-only | Terminates |
| `Serial_Put[_Line]` | `S'Length <= 1_024` | Writes only the fixed UART registers | UART MMIO / port only | Bounded TX-FIFO spin per character (ARM64: 200,000 polls; drops character on timeout) |
| `Serial_Try_Get_Char` | — | Non-blocking read of the fixed UART | UART only | Terminates |
| `HW_Spin_Lock` | Lock not held by this thread | Returns only when exclusive ownership is acquired; acquire ordering | Lock word | **Liveness assumed** (no fairness guarantee from hardware exclusives) |
| `HW_Spin_Unlock` | Lock held | Release ordering; ownership dropped | Lock word | Terminates |
| `HW_Pause` | — | `yield` / `pause` hint; does not change publication state | none | Terminates |
| `HW_Install_Cell_S2_Table` | `S2_Table_Hardware_Safe (Table, Arch)`: hypervisor frames 0..7 unmapped and **W^X on every entry** (proved for all builders) | Copies the SPARK-built table into the cell's static L1/L2 (ARM64) or PML4/PDPT/PD (x86) pages, built by the verified `Build_ARM64_S2_Hierarchy` / `Build_X86_NPT_Hierarchy`; encodes `VTTBR_EL2` with `VMID = Cell` (verified `Encode_ARM64_VTTBR`) or writes `NCR3` (verified VMCB writer); issues `dsb ish` / `mfence`. **Identity map `VA = PA` is assumed** | Only the static per-cell table pages and that cell's context/VMCB | Terminates |
| `HW_Get_Default_Payload_Hash` | — | SHA-256 (verified SPARKNaCl) over the embedded `.rodata` payload delimited by linker symbols; length clamped to `1 .. 65_536` | Read-only `.rodata` | Terminates |
| `HW_Scrub_And_Load_Cell_Payload` | `Scrub_Plan_Covers_Required_Regions (Plan)` (full 512×4 KiB code frame; full data frame, or 511 pages when an authorized arena is preserved); either boot not yet published **or the lock is held**. The plan comes from the verified `Compute_Cell_Scrub_Plan`, which checks frame ownership, RX/RW permissions and code ≠ data | Zeroes **exactly** the plan's page ranges using a frame-indexed (`Allocatable_Frame_Index`) primitive, so hypervisor frames 0..7 cannot be named. Copies the payload into the code frame, returns SHA-256 **over the bytes read back from guest RAM**, and returns `Entry_PA = Expected_Cell_Frame_PA (Code_Frame)`. ARM64: `dc cvau` over the loaded range followed by `ic ialluis`. Builds the initial context/VMCB via the verified `Build_ARM64_Initial_Context` / `Build_X86_Initial_VMCB` | That cell's two frames plus its context/VMCB | Terminates (bounded loops) |
| `HW_Run_Guest_Step` | Lock **not** held; boot published; S2 installed and payload loaded for `Cell`. The runtime additionally holds a verified `Cell_Execution_Lease` for the current epoch (`Acquire_Guest_Step_Lease`) | Injects return values (verified `Prepare_*_Guest_Step`), performs one world switch (`nh_el2_run_guest` / `nh_x86_svm_vmrun`), and decodes the exit with verified `Decode_*_Guest_Exit`. Guest runs with `HCR_EL2.VM = 1` / `NP_ENABLE = 1` and ASID/VMID = Cell (ISA proofs T01, T03a, T03b) | That cell's context/VMCB; guest-side writes are confined by Stage-2/NPT (**hardware assumption**) | **Termination assumed**: relies on guest trap/intercept (HVC/VMMCALL, Stage-2 fault, HLT, IRQ) returning control |
| `HW_Poweroff` | Called only when the verified runtime authorizes it: signed `Op_System_Poweroff`, diagnostic profile, or failed boot check | PSCI `SYSTEM_OFF` / QEMU debug-exit, then `wfi` / `hlt` loop | none | `No_Return` |

### Typed interfaces instead of raw addresses

No subprogram in `NakedHyper_HW` accepts an arbitrary physical address. Every memory-modifying primitive takes `Cell_ID`, `Allocatable_Frame_Index` (via `Cell_Scrub_Plan`), or SPARK-built typed pages (`S2_L2_Table`). The baseline `access procedure` worker callback and the raw `Start_PA` / `Dest_PA` scrub/copy interfaces were removed. The five raw VMCB `Address` overlays were replaced by verified byte-packed accessors in `NakedHyper_Arch_Spec`.

## 3. Explicit trusted assumptions (complete list)

| ID | Assumption | Why it cannot be proved here | Mitigation / evidence |
|---|---|---|---|
| H1 | ARMv8-A Stage-2 (`HCR_EL2.VM`, `VTTBR_EL2`, `VTCR_EL2`) and AMD-V NPT (`NP_ENABLE`, `NCR3`, ASID) enforce the installed tables | Silicon behaviour | QEMU rogue cross-cell read trapped on both architectures (diagnostic suite); register values proved at ERET/VMRUN (T01, T03a) |
| H2 | EL2 Stage-1 and x86-64 Ring-0 page tables identity-map hypervisor RAM (`VA = PA`), so `'Address` of a static table equals the PA written to `VTTBR_EL2` / `NCR3` / `VMCB_PA` | Linker and boot assumption | Boot PTE construction checked in T05; linker script W^X audit (`audit_baremetal_elf.py`) |
| H3 | `ldaxr`/`stlxr` exclusives and `xchgb` give mutual exclusion; `ldar`/`stlr`, `dsb`, `mfence` give the documented ordering | ISA memory model; no Arm/x86 axiomatic weak-memory model in this toolchain | Release/acquire boot publication and lock usage model-checked in TLA+ under an SC abstraction (see SECURITY_INVARIANTS §6) |
| H4 | TLB / I-cache maintenance (`tlbi vmalls12e1`, `dc cvau` + `ic ialluis`, VMCB `TLB_CONTROL`) takes effect before the next guest instruction | Microarchitecture | Sequence order proved in T03a / T04 |
| H5 | PSCI firmware (`SMC #0`) and LAPIC/UART platform registers behave per specification | Firmware / platform | QEMU only; physical runbook in PERFORMANCE_COMPARISON.md |
| H6 | GNAT 14/16 code generation preserves source semantics; freestanding RTS (`runtime*/adainclude`) is correct | Compiler / RTS | Runtime checks enabled (`-gnato`, no `-gnatp`); fail-safe `Last_Chance_Handler` halts deterministically (ARM64 EL2 uses `smc #0`) |
| H7 | SPARKNaCl 4.0.1 Ed25519 / SHA-256 are functionally correct | External library (upstream SPARK-proved for AoRTE, not full functional correctness) | Host suite tamper, replay and rollback tests |
| H8 | Linker symbols `nh_guest_*_{start,end}` delimit the embedded payload | Linker | Length clamped to `1 .. 65_536`; post-load SHA-256 must match the signed manifest before boot (`Finalize_Verified_Hardware_Reload`) |
| H9 | Static stacks (BSP 256/512 KiB, AP 32 KiB, secondary 16 KiB) do not overflow | No stack-usage proof (GNATstack not available) | Unmapped guard pages below BSP and AP stacks (T05); AP `Core_ID in 1..15` guard (T04) |
| H10 | Guest execution eventually traps back (termination of `HW_Run_Guest_Step`) | Depends on guest behaviour: **no preemption intercept is configured** (`HCR_GUEST_VAL` = `RW|TSC|VM`, no `IMO`; VMCB intercepts only `HLT`/`SHUTDOWN`/`VMRUN`/`VMMCALL`, no `INTR`) | **Residual limitation L-1.** A guest that never traps monopolises its own core. Isolation is unaffected, and the restart path fails closed: `Wait_For_Cell_Core_Quiesced` is bounded by `Max_Quiesce_Polls` and the cell remains `Restarting` with DMA off. The restart cannot complete, so this is an availability gap. Remediation: enable `HCR_EL2.IMO` with an EL2 timer, or the VMCB `INTR` intercept |
| H11 | DMA: no physical DMA-capable device is assigned in the shipped configuration; `NakedHyper_IOMMU` is a verified *policy model*, but no hardware IOMMU (SMMU / AMD-Vi) is programmed | No IOMMU driver exists | DMA quiescing is proved at the policy level and model-checked; hardware enforcement is **not** implemented (see SECURITY_INVARIANTS §3) |
