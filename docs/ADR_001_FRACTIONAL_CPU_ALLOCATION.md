# ADR-001: Formally Verified Fractional CPU Allocation via Deterministic Temporal Partitioning

- **Status:** Accepted
- **Date:** 2026-12-18
- **Target Architectures:** `x86-64` (AMD-V SVM + Hardware NPT) and `ARM64` (ARMv8-A EL2 + `VTTBR_EL2` Stage-2 MMU)
- **Verification Scope:** SPARK 2014 (`GNATprove`, 0 unproved / 0 justified VCs), TLA+ (`TLC`), SMT-LIB2 Machine-Code ISA Proofs (`Z3` / `cvc5`), and `tcb-minimization` CI Ratchet

---

## 1. Context and Problem Statement

NakedHyper was originally designed exclusively around **1-to-1 physical core pinning** (`Cell_Owns_Core`, proved disjoint by `Theorem_Disjoint_Core_Pinning`): Core `0` executes the Ed25519-authenticated control plane while physical cores `1..N` each run at most one isolated guest cell continuously.

While 1-to-1 dedicated pinning eliminates vCPU time-slicing jitter for latency-critical dedicated appliances, it leaves two critical gaps:

1. **Sub-Core Appliance Consolidation:** Lightweight bare-metal appliances (`NakedDNS`, `NakedKMS`, telemetry agents, micro-KV shards) often require `0.01` to `0.50` CPU. Requiring a dedicated physical core per cell restricts guest density to $N - 1$ cells on an $N$-core machine.
2. **Non-Cooperative Guest Preemption (Residual Limitation `L-1` / Assumption `H10`):** Baseline guest execution (`HCR_GUEST_VAL` without `IMO` on ARM64; VMCB without `INTERCEPT_INTR` / `V_INTR_MASKING` on x86-64) relied on guests trapping via hypercalls or faults. A non-yielding guest spinning with guest interrupts disabled (`msr daifset, #15` or `cli; jmp .`) could monopolize its physical core indefinitely and prevent cell restart from completing.

We must extend NakedHyper to support **fractional CPU allocations from `0.01` to `1.00` CPU in `0.01` CPU increments** across multiple isolated cells on a single physical core, enforced independently of guest cooperation, **without** introducing Linux, POSIX, dynamic memory allocation, floating-point arithmetic, or any weakening of existing Dedicated Mode performance and spatial isolation guarantees.

---

## 2. Architectural Decisions

### Decision 1: Dual Per-Core Execution Modes (`Mode_Dedicated` vs. `Mode_Fractional`)

Each guest physical core (`Guest_Core_ID` in `1 .. Max_Cores - 1`) operates in one of three explicit partition modes:

- `Core_Unassigned`: No guest cells are authorized to execute on the core (`Core 0` is permanently `Core_Unassigned` for guests by `Partition_Well_Formed`).
- `Core_Dedicated`: Preserves NakedHyper's existing exclusive 1-to-1 physical-core pinning (`P.Core_Owners (Core) = C`). No periodic replenishment timer or round-robin context-switching is active during steady-state execution. Hardware preemption is armed **only** on demand when `Begin_Cell_Restart` needs to force an immediate world-switch exit from a non-yielding guest (eliminating limitation `L-1` with zero steady-state overhead).
- `Core_Fractional`: Authorizes $1 \dots M$ isolated single-vCPU cells (`M <= Max_Cells`) to share the physical core under a deterministic periodic budget scheduler with hardware-enforced timer preemption.

Dedicated and fractional cores may operate **simultaneously** on different physical cores of the same machine (e.g., Core 1 in `Core_Dedicated` running a 1.00 CPU latency-critical cell while Core 2 in `Core_Fractional` multiplexes fractional cells).

### Decision 2: Generalized Core Ownership & Single-Core-Per-Cell Affinity

To avoid weakening existing proofs while preventing multi-core VMCB/context races:

1. `Cell_Owns_Core (P, Cell, Core)` continues to denote **exclusive dedicated ownership** (`P.Core_Modes (Core) = Core_Dedicated and P.Core_Owners (Core) = Cell`), preserving `Theorem_Disjoint_Core_Pinning` verbatim.
2. `Cell_Authorized_On_Core (P, Cell, Core)` denotes **authorized execution** (either exclusive ownership on a `Core_Dedicated` core or admitted temporal sharing on a `Core_Fractional` core).
3. Every cell is a **single-vCPU cell** mapped to at most one physical core (`P.Cell_Core (Cell) in Opt_Core_ID`), establishing `Theorem_Single_Core_Per_Cell`:
   $$\forall c \in \text{Cell\_ID},\; k_1, k_2 \in \text{Core\_ID}:\; \text{Authorized}(c, k_1) \land \text{Authorized}(c, k_2) \implies k_1 = k_2$$
   Consequently, a cell's architectural context (`ARM64_Guest_Ctx` / `VMCB` + `GPRs` + `FP/SIMD`) is accessed by **at most one physical core**, structurally eliminating cross-core context corruption without per-cell context locks.

### Decision 3: Fixed-Point Centi-CPU Quotas & Overflow-Free 64-Bit Monotonic Tick Accounting

- Floating-point arithmetic is **prohibited** in hypervisor scheduling and admission control.
- CPU shares are represented in integer **centi-CPU units** (`CPU_Share_Percent` in `0 .. 100`, where `1` unit = `0.01 CPU` and `100` units = `1.00 CPU`).
- Scheduling periods `Period_Us` are configurable in `[100, 1_000_000]` microseconds (evaluating `100 µs`, `1,000 µs` = `1 ms`, and `10,000 µs` = `10 ms`).
- For a core monotonic timer frequency $f_{\text{hz}} \in [10^6, 10^{10}]$ Hz:
  $$P_{\text{ticks}} = \left\lfloor \frac{\text{Period\_Us} \times f_{\text{hz}}}{1{,}000{,}000} \right\rfloor \ge 100, \qquad Q_c = \left\lfloor \frac{P_{\text{ticks}} \times \text{Share}_c}{100} \right\rfloor \ge 1, \qquad R_{\text{ticks}} = \left\lfloor \frac{P_{\text{ticks}} \times \text{Reserve}}{100} \right\rfloor$$
  Because $\text{Period\_Us} \times f_{\text{hz}} \le 10^6 \times 10^{10} = 10^{16} < 2^{64} - 1$ and $P_{\text{ticks}} \times 100 \le 10^{12} < 2^{64} - 1$, every tick conversion is proved free of 64-bit unsigned overflow by `GNATprove`.
- **Phase-Locked Replenishment Grid:** Period boundaries advance along $T_{k+1} = T_0 + (k + 1) \cdot P_{\text{ticks}}$ rather than `Now + P_ticks`, preventing cumulative timing drift over arbitrarily long runs.

### Decision 4: Admission Control & Explicit Hypervisor Overhead Attribution

- **Admission Inequality:** A fractional core configuration with cells $C_K$ and hypervisor reserve $r \in [0, 99]$ centi-CPU is admitted if and only if:
  $$\sum_{c \in C_K} \text{Share}_c + r \le 100 \quad \land \quad \sum_{c \in C_K} Q_c + R_{\text{ticks}} \le P_{\text{ticks}}$$
  Any configuration exceeding physical core capacity `100` (`1.00 CPU`) is deterministically rejected (`Status_Out_Of_Capacity`).
- **Four-Point Per-Slice Cycle Attribution:** Every dispatch cycle records monotonic hardware timestamps $(t_{\text{sched\_in}}, t_{\text{guest\_in}}, t_{\text{guest\_out}}, t_{\text{sched\_out}})$:
  - $\Delta_{\text{guest}} = t_{\text{guest\_out}} - t_{\text{guest\_in}}$ is charged against the cell's `Remaining_Ticks`.
  - $\Delta_{\text{ctx}} = (t_{\text{guest\_in}} - t_{\text{sched\_in}}) + (t_{\text{sched\_out}} - t_{\text{guest\_out}})$ is charged to per-core context-switch and hypervisor scheduling overhead counters.
  - Preemption IRQ exits additionally increment per-core IRQ handling counters and track maximum per-period budget overrun $\max(0, \text{Consumed}_c - Q_c)$.

### Decision 5: Strict Mode (Default) vs. Work-Conserving Mode (Optional)

- **Strict Mode (`Work_Conserving = False`, default):** Only `Sched_Runnable` cells with `Remaining_Ticks > 0` may execute. When `Remaining_Ticks` reaches `0`, the cell enters `Sched_Throttled` for the remainder of the current period. Unused capacity from stopped, blocked, faulted, or under-allocated cells **never** allows any cell to exceed its configured quota.
- **Work-Conserving Mode (`Work_Conserving = True`, optional):** Guaranteed quotas retain strict priority: `Sched_Throttled` cells may receive bounded slack slices **only** when zero `Sched_Runnable` cells have `Remaining_Ticks > 0` and unreserved ticks remain before `Next_Replenish_Tick - Reserve_Ticks`. Slack consumption is tracked in a dedicated `Slack_Ticks` counter so guaranteed-budget accounting remains exact.

### Decision 6: Hardware-Backed Preemption & Full Context Isolation (`ARM64 EL2` & `x86-64 SVM`)

Guest timers and voluntary hypercalls are treated as **untrusted**. Preemption uses hypervisor-owned hardware timers that trap unconditionally regardless of guest interrupt masking:

1. **ARM64 (`ARMv8-A EL2`):**
   - Program per-core GICv2 Distributor/CPU Interface (`GICD` `0x0800_0000`, `GICC` `0x0801_0000` — mapped `RW+NX` in EL2 Stage-1, **unmapped** in guest `VTTBR_EL2` Stage-2) to enable Non-Secure EL2 Physical Hypervisor Timer PPI **INTID 26**.
   - Arm `CNTHP_TVAL_EL2` + `CNTHP_CTL_EL2 = 1` for the exact slice budget (or dedicated quiesce quantum) before `ERET`, and set **`HCR_EL2.IMO = 1`** (`HCR_GUEST_VAL = (1 << 31) | (1 << 19) | (1 << 4) | (1 << 0)`).
   - Under ARMv8-A architecture rules, `HCR_EL2.IMO = 1` routes all physical IRQs directly to `VBAR_EL2` Lower-EL IRQ (`+0x480`) **even when the EL1 guest masks `PSTATE.I = 1`**, while EL2 itself executes with `PSTATE.I = 1` so hypervisor execution is never re-entrantly interrupted.
   - Preserve full guest GPRs (`X0..X30`), exception/stack state (`SP_EL0`, `SP_EL1`, `ELR_EL2`, `SPSR_EL2`), EL1 virtual-memory & interrupt control registers (`SCTLR_EL1`, `TTBR0_EL1`, `TTBR1_EL1`, `TCR_EL1`, `MAIR_EL1`, `VBAR_EL1`, `ESR_EL1`, `FAR_EL1`, `CONTEXTIDR_EL1`, `TPIDR_EL0/EL1`, `CPACR_EL1`, `CNTV_CTL_EL0`, `CNTV_CVAL_EL0`), and 32 × 128-bit NEON FP/SIMD state (`Q0..Q31`, `FPSR`, `FPCR`).
   - Switch `VTTBR_EL2` (8-bit VMID `Cell`) and execute `tlbi vmalls12e1` + `dsb ish` + `isb` on guest entry.

2. **x86-64 (`AMD-V SVM`):**
   - Set **`INTERCEPT_INTR` (bit 0 at VMCB `0x00C`)** and **`V_INTR_MASKING = 1` (bit 24 at VMCB `0x060`)** in every verified VMCB constructed by `NakedHyper_Arch_Spec`.
   - Under AMD64 APM Vol. 2 §15.21.1, `V_INTR_MASKING = 1` causes physical interrupts during guest execution to obey **Host `RFLAGS.IF`** rather than Guest `RFLAGS.IF`. Thus a malicious guest executing `cli; jmp .` **cannot** mask the hypervisor's Local APIC timer.
   - Arm the per-core **Local APIC Timer in One-Shot Mode** (vector `0xEF`) for the slice budget before `VMRUN`, enable Host `IF` across `VMRUN` (`sti; vmrun; cli` with `stgi`/`clgi` discipline), and disarm the LAPIC timer immediately on `#VMEXIT` (`VMEXIT_INTR = 0x060`).
   - Preserve full VMCB state, `VMSAVE`/`VMLOAD` hidden segment/syscall state (`FS`, `GS`, `TR`, `LDTR`, `KernelGSBase`, `STAR`, `LSTAR`, `CSTAR`, `SFMASK`, `SYSENTER_*`), 14 non-VMCB GPRs (`%rbx..%r15`), and 512-byte 16-byte-aligned `FXSAVE64`/`FXRSTOR64` x87/SSE/SIMD state per cell.
   - Switch `N_CR3` per cell and enforce valid hardware ASID assignment (`1 .. NASID - 1`) with `TLB_CONTROL` flush on shared-core context switches.

### Decision 7: Scaling Bounded Static Capacity to `Max_Cells = 104`

To natively support the `100 cells × 0.01 CPU` density target without dynamic allocation:

- `Max_Cells` is increased from `8` to `104` inside `NakedHyper_Types`.
- With `Max_Frames = 256` (`512 MiB` physical window) and `Hypervisor_Reserved_Frames = 8` (`0 .. 16 MiB` hypervisor memory), `248` allocatable `2 MiB` frames (`8 .. 255`) accommodate up to `124` 2-frame cells (`100` cells use frames `8 .. 207` = `400 MiB` guest RAM + `16 MiB` hypervisor RAM = `416 MiB <= 512 MiB`).
- Static `.bss` tables for `104` cells require `~1.1 MiB` on ARM64 and `~1.9 MiB` on x86-64, fitting comfortably inside the `16 MiB` hypervisor-owned frames `0..7` while keeping 8-bit ARM64 VMIDs (`1..104 <= 255`) injective.

---

## 3. Consequences

- **Positive:** Dedicated Mode retains zero periodic timer interrupts and zero context-switch overhead; Fractional Mode enforces `0.01 .. 1.00` CPU quotas within one hardware preemption latency independently of guest cooperation; residual limitation `L-1` (non-yielding guest blocking restart) is eliminated in both modes; all scheduling policy and budget arithmetic remain `100% SPARK_Mode => On` with zero dynamic memory and zero floating-point operations.
- **Trade-offs:** Static `.bss` footprint increases by ~1.5–2.0 MiB to pre-allocate page tables and architectural contexts for `104` cells (still well within the fixed `16 MiB` hypervisor reservation). Adding FP/SIMD context switching and hardware timer programming slightly increases the reviewed assembly / `hw.adb` TCB (~90–140 ELOC), which is explicitly accounted for and machine-checked in `verification/tcb_budget.json` and `verify_assembly_isa.py`.
