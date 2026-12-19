# NakedHyper — Formal Specification for Fractional CPU Allocation & Temporal Partitioning

> **Specification-First Discipline:** This document defines the formal state space, functional contracts, invariants, hardware trust assumptions, non-claims, and acceptance criteria prior to production code implementation. All production SPARK units (`NakedHyper_Sched`, `NakedHyper_Partitions`, `NakedHyper_Lifecycle`, `NakedHyper_Control`, `NakedHyper_Arch_Spec`, `NakedHyper_Runtime_Core`, `NakedHyper_Runtime`) and TLA+ specifications (`TemporalPartitioningAndPreemption.tla`, `SpatialIsolation.tla`, `CellLifecycleAndRestart.tla`, `MultiCoreRestartAndExecution.tla`) must discharge these obligations without weakening existing guarantees.

---

## 1. Mathematical Domains and Fixed-Point Representation

Let:
- $\text{Cells} = \{1, \dots, N_{\text{cells}}\}$ with $N_{\text{cells}} = 104$ (`Max_Cells`).
- $\text{Cores} = \{0, \dots, N_{\text{cores}} - 1\}$ with $N_{\text{cores}} = 16$, $\text{BSP} = 0$, and $\text{GuestCores} = \{1, \dots, 15\}$.
- $\text{Frames} = \{0, \dots, 255\}$ (`256 × 2 MiB = 512 MiB`), split into $\text{HypFrames} = \{0, \dots, 7\}$ and $\text{GuestFrames} = \{8, \dots, 255\}$.
- **CPU Share Domain (Fixed-Point Centi-CPU):**
  $$\text{Share} \in \{1, \dots, 100\}, \qquad \text{Reserve} \in \{0, \dots, 99\}, \qquad \text{Capacity} = 100 \text{ units } (1.00\text{ CPU}, \text{step } 0.01\text{ CPU}).$$
  Zero floating-point types or operations exist anywhere in the hypervisor.
- **Timing Domain (64-Bit Unsigned Monotonic Hardware Ticks):**
  - Configured period: $P_{\mu\text{s}} \in [100, 1{,}000{,}000]\;\mu\text{s}$ (nominal evaluation points: $100\;\mu\text{s}$, $1{,}000\;\mu\text{s}$, $10{,}000\;\mu\text{s}$).
  - Calibrated monotonic hardware counter frequency: $f_{\text{hz}} \in [10^6, 10^{10}]\;\text{Hz}$.
  - Period and quota in ticks:
    $$P_{\text{ticks}} = \left\lfloor \frac{P_{\mu\text{s}} \cdot f_{\text{hz}}}{10^6} \right\rfloor, \qquad Q_c = \left\lfloor \frac{P_{\text{ticks}} \cdot s_c}{100} \right\rfloor, \qquad R_{\text{ticks}} = \left\lfloor \frac{P_{\text{ticks}} \cdot r}{100} \right\rfloor.$$
  - Since $P_{\mu\text{s}} \ge 100$ and $f_{\text{hz}} \ge 10^6$, $P_{\text{ticks}} \ge 100$, ensuring $Q_c \ge 1$ for every $s_c \ge 1$.
  - Since $P_{\mu\text{s}} \cdot f_{\text{hz}} \le 10^{16} < 2^{64} - 1$, all products fit in `Interfaces.Unsigned_64` without overflow.

---

## 2. Generalized Core Ownership & Admission Control

### 2.1 Core Execution Modes
Each $k \in \text{Cores}$ has mode $M(k) \in \{\text{Unassigned}, \text{Dedicated}, \text{Fractional}\}$:
1. $M(0) = \text{Unassigned}$ (Core 0 never executes guest cells).
2. If $M(k) = \text{Dedicated}$, there exists a unique owner $c = \text{CoreOwner}(k) \in \text{Cells}$ (`Cell_Owns_Core (P, c, k)`), and $\forall c' \ne c:\; \neg \text{Authorized}(c', k)$.
3. If $M(k) = \text{Fractional}$, $\text{CoreOwner}(k) = \text{No\_Cell}$ (no cell holds *exclusive* ownership), and a subset $A_k \subseteq \text{Cells}$ of $0 \dots N_{\text{cells}}$ cells have $\text{Authorized}(c, k) = \text{True}$.
4. **Single-vCPU Cell Affinity (`Theorem_Single_Core_Per_Cell`):**
   $$\forall c \in \text{Cells},\; k_1, k_2 \in \text{Cores}:\; \text{Authorized}(c, k_1) \land \text{Authorized}(c, k_2) \implies k_1 = k_2.$$

### 2.2 Fractional Admission Control Predicate
Admitting cell $c$ with share $s_c \in [1, 100]$ onto fractional core $k$ with configured reserve $r_k \in [0, 99]$ succeeds (`Status_OK`) if and only if:
1. $M(k) = \text{Fractional}$, $c$ is not already assigned to another core,
2. $\sum_{x \in A_k} s_x + s_c + r_k \le 100$, and
3. $\sum_{x \in A_k} Q_x + Q_c + R_{k,\text{ticks}} \le P_{k,\text{ticks}}$.

Otherwise admission fails closed (`Status_Out_Of_Capacity` or `Status_Resource_Busy`) with state unchanged ($S = S_{\text{old}}$).

---

## 3. Per-Core Scheduler State Machine

Each cell $c$ registered on core $k$ has scheduler state:
$$\sigma(c) \in \{\text{Unregistered}, \text{Stopped}, \text{Runnable}, \text{Running}, \text{Blocked}, \text{Throttled}, \text{Faulted}\}$$

### 3.1 Coupling with Hypervisor Cell Lifecycle (`Cell_State`)
| Lifecycle `Cell_State` | Permitted Scheduler State $\sigma(c)$ | Semantics |
|---|---|---|
| `Cell_Unconfigured` | `Sched_Unregistered` | No core or frames owned. |
| `Cell_Stopped` | `Sched_Stopped` | Configured, scrubbed, awaiting boot. Not dispatchable. |
| `Cell_Restarting` | `Sched_Stopped` | Quiescing / scrubbing / reloading RAM. Not dispatchable (`Active_Cell /= c`). |
| `Cell_Faulted` | `Sched_Faulted` | Quarantined on Stage-2/NPT violation or unexpected trap. Not dispatchable. |
| `Cell_Running` | `Sched_Runnable`, `Sched_Running`, `Sched_Blocked`, `Sched_Throttled` | Live epoch; eligible for temporal partitioning according to budget & readiness. |

### 3.2 Per-Cell Budget & Telemetry Fields
For each registered cell $c$ on core $k$:
- `Share_Percent` $s_c \in [1, 100]$
- `Quota_Ticks` $Q_c \in [1, P_{\text{ticks}}]$
- `Remaining_Ticks` $B_c \in [0, Q_c]$
- `Consumed_In_Period` $U_c \in \mathbb{N}_{64}$
- `Total_Guest_Ticks`, `Total_Slack_Ticks`, `Max_Overrun_Ticks`, `Preempt_Count`, `Dispatch_Count`, `Throttle_Count` $\in \mathbb{N}_{64}$

For each core $k$:
- `Mode` $\in \{\text{Dedicated}, \text{Fractional}\}$, `Work_Conserving` $\in \mathbb{B}$ (default `False`)
- `Period_Us`, `Timer_Hz`, `Period_Ticks` $P_k$, `Reserve_Percent` $r_k$, `Reserve_Ticks` $R_k$
- `Period_Start_Tick` $T_{\text{start}}$, `Next_Replenish_Tick` $T_{\text{next}} = T_{\text{start}} + P_k$, `Period_Count` $\in \mathbb{N}_{64}$
- `Active_Cell` $\in \text{Cells} \cup \{0\}$ (`No_Cell`), `RR_Cursor` $\in [0, N_{\text{cells}}]$
- `Total_Ctx_Switch_Ticks`, `Total_IRQ_Overhead_Ticks`, `Total_Idle_Ticks` $\in \mathbb{N}_{64}$

### 3.3 Core Scheduling Transitions

1. **`Replenish_If_Due (S, Now_Tick)`**:
   - Triggered when `Now_Tick >= S.Next_Replenish_Tick` and `S.Active_Cell = No_Cell`.
   - Advances `(Period_Start_Tick, Next_Replenish_Tick)` on the exact phase-locked grid $T_0 + m \cdot P_k$ such that `Period_Start_Tick <= Now_Tick < Next_Replenish_Tick`.
   - For every registered cell $c \in A_k$:
     - Resets $B_c := Q_c$ and $U_c := 0$.
     - If $\sigma(c) = \text{Throttled}$, transitions $\sigma(c) := \text{Runnable}$.
     - Preserves $\sigma(c) \in \{\text{Stopped}, \text{Faulted}\}$ unchanged (never resurrects a stopped, restarting, or faulted cell!).
     - Wakes timer-blocked cells ($\sigma(c) = \text{Blocked}$ with periodic wake armed) to `Runnable`; IPC-blocked cells remain `Blocked` until woken or timeout.

2. **`Dispatch_Next_Cell (S, Now_Tick, Selected_Cell, Quantum_Ticks)`**:
   - Precondition: `Scheduler_Well_Formed (S)` and `S.Active_Cell = No_Cell`.
   - Scans `Order (1 .. Count)` cyclically starting at `(RR_Cursor mod Count) + 1`:
     - **Pass 1 (Strict Guaranteed Budget):** Selects the first cell $c$ with $\sigma(c) = \text{Runnable} \land B_c > 0$. Sets $\sigma(c) := \text{Running}$, `S.Active_Cell := c`, `RR_Cursor := idx`, and `Quantum_Ticks := B_c` (capped by `Next_Replenish_Tick - Now_Tick` if positive, min `1`).
     - **Pass 2 (Optional Work-Conserving Slack, ONLY if `S.Work_Conserving = True` and Pass 1 found no cell):** If `Now_Tick + S.Reserve_Ticks < S.Next_Replenish_Tick`, selects the first $\sigma(c) = \text{Throttled}$ cell, marks `Running_On_Slack := True`, sets $\sigma(c) := \text{Running}$, `S.Active_Cell := c`, and `Quantum_Ticks := Min (Default_Slack_Ticks, S.Next_Replenish_Tick - S.Reserve_Ticks - Now_Tick)`.
     - **Idle:** Otherwise returns `Selected_Cell = No_Cell`, `Quantum_Ticks = 0` (`S.Active_Cell = No_Cell`).

3. **`Commit_Executed_Slice (S, Cell, Elapsed_Guest_Ticks, Ctx_Ticks, Reason)`**:
   - Precondition: `Scheduler_Well_Formed (S)` and `S.Active_Cell = Cell` and $\sigma(\text{Cell}) = \text{Running}$.
   - Clears `S.Active_Cell := No_Cell`.
   - Charges `Ctx_Ticks` to `Total_Ctx_Switch_Ticks` (and `Total_IRQ_Overhead_Ticks` when `Reason = Slice_Timer_Preempt`).
   - **Budget Deduction (Strict Mode / Guaranteed Slice):**
     - $U'_c = \text{Sat\_Add}(U_c, \Delta_{\text{guest}})$.
     - $B'_c = \max(0, B_c - \Delta_{\text{guest}})$ (never underflows, never increases!).
     - If $U'_c > Q_c$, updates `Max_Overrun_Ticks := Max (Max_Overrun_Ticks, U'_c - Q_c)`.
   - **Next State Determination:**
     - `Slice_Faulted` $\implies \sigma'(c) = \text{Faulted}$.
     - `Slice_Stopped_Or_Stale` $\implies \sigma'(c) = \text{Stopped}$.
     - `Slice_Blocked` $\implies \sigma'(c) = \text{Blocked}$ (even if $B'_c = 0$; on wake within the same period, transitions to `Throttled` if $B'_c = 0$ else `Runnable`!).
     - `Slice_Preempted` or `Slice_Yielded` $\implies \sigma'(c) = (\text{if } B'_c = 0 \text{ then } \text{Throttled else } \text{Runnable})$.

---

## 4. The 15 Mandatory Formal Properties & Evidence Mapping

Every required property is proved, model-checked, ISA-verified, or empirically validated under explicitly stated assumptions:

| # | Property | Formal Statement | Verification Method & Target |
|---|---|---|---|
| **P1** | **CPU-budget conservation** | $\sum_{c \in A_k} Q_c + R_k \le P_k \;\land\; \forall c \in A_k:\; B_c \le Q_c \;\land\; \sum_{c \in A_k} B_c + R_k \le P_k$. In strict mode, total remaining + non-overrun consumed ticks never exceed $P_k - R_k$. | **SPARK Proved** (`NakedHyper_Sched.Scheduler_Well_Formed`, `Ghost_Sum_Quotas`, `Ghost_Sum_Remaining`, `Theorem_Budget_Conservation`) + **TLC Model-Checked** (`BudgetConservationInvariant`). |
| **P2** | **No unauthorized CPU-budget increase** | Across any non-replenishment step (`Dispatch`, `Commit`, `Block`, `Wake`, `Fault`, `Stop`), $\forall c:\; B'_c \le B_c$, and for all $c' \ne \text{Active}:\; B'_{c'} = B_{c'}$. In strict mode, $\sigma(c) = \text{Running} \implies B_{\text{pre},c} > 0$. | **SPARK Proved** (`Commit_Executed_Slice`, `Dispatch_Next_Cell`, `Block_Cell`, `Wake_Cell` postconditions + `Theorem_No_Unauthorized_Budget_Increase`) + **TLC** (`NoUnauthorizedBudgetIncreaseInvariant`). |
| **P3** | **Bounded budget overrun based on hardware preemption latency** | Under assumption **H12** ($\Delta_{\text{guest}} \le \text{Quantum} + \Delta_{\text{preempt}}$), every cell satisfies $U_c \le Q_c + \Delta_{\text{preempt}}$ throughout the **entire** scheduling period (at most one overrun per period, on the final quantum that drives $B_c \to 0$). | **SPARK Proved** (`Theorem_Bounded_Period_Overrun`: $B_c + U_c = Q_c$ prior to exhaustion $\land\; \Delta \le B_c + \Delta_{\text{preempt}} \implies U'_c \le Q_c + \Delta_{\text{preempt}} \land (\text{if } U'_c \ge Q_c \text{ then } B'_c = 0 \land \sigma' \ne \text{Runnable})$) + **TLC** (`BoundedBudgetOverrunInvariant`) + **Measured** on QEMU. |
| **P4** | **No simultaneous execution of multiple cells on a single logical CPU** | $\forall k:\; |\{c \in A_k : \sigma(c) = \text{Running}\}| \le 1$, and (`Active_Cell = c \iff \sigma(c) = \text{Running}`). Combined with `Theorem_Single_Core_Per_Cell`, no cell runs on two cores and no core runs two cells. | **SPARK Proved** (`Scheduler_Well_Formed` bijection + `Theorem_Mutual_Exclusion_On_Core` + `Theorem_Single_Core_Per_Cell`) + **TLC** (`SingleCellPerCoreInvariant`). |
| **P5** | **No unauthorized guest-context access** | Core $k$ invokes `HW_Run_Guest_Quantum (Cell, ...)` **only** when holding an active epoch-bound lease with `Cell_Authorized_On_Core (P, Cell, k)` and `Active_Cell (k) = Cell`. Register bijections never read/write outside `Cell`'s context block. | **SPARK Proved** (`Acquire_Core_Guest_Lease` postcondition & `HW_Run_Guest_Quantum` caller precondition) + **ISA SMT Proved** (`T01`, `T03a`, `T03b` memory frame preservation). |
| **P6** | **Preservation of spatial isolation during context switching** | Context switching never mutates `Partitions` or `S2_L2_Table`; `HW_Run_Guest_Quantum` requires `Ghost_S2_Installed (Cell)`; entry assembly loads `Cell`'s `VTTBR_EL2` (`VMID = Cell`, `tlbi vmalls12e1`, `HCR_EL2.VM = 1`) or `Cell`'s `VMCB` (`NP_ENABLE = 1`, `N_CR3 = Cell_NPT`, valid `ASID` + TLB flush). | **SPARK Proved** (`NakedHyper_S2MMU`, `NakedHyper_Arch_Spec`, `NakedHyper_Runtime_Core`) + **ISA SMT Proved** (`T01`, `T03a`, `T03b`) + **TLC** (`SpatialIsolationPreservedAcrossSwitchInvariant`) + **QEMU Tested** (rogue cross-cell read on shared fractional core). |
| **P7** | **Starvation freedom for admitted runnable cells** | Every admitted cell $c \in A_k$ with $\sigma(c) = \text{Runnable}$ (or $\text{Throttled}$ awaiting replenishment) and $Q_c \ge 1$ is eventually dispatched ($\Box(\text{AdmittedRunnable}(c) \implies \Diamond(\sigma(c) = \text{Running}))$) even in the presence of non-cooperative spinning sibling cells. | **TLC Model-Checked** (temporal liveness `AdmittedRunnableCellsNeverStarve` under hardware timer preemption fairness **H12**) + **SPARK Proved** (cyclic RR cursor progress `Theorem_Round_Robin_Progress`). |
| **P8** | **Bounded scheduling latency under stated timing assumptions** | Within one period $P_k$, if $R_k \ge |A_k| \cdot (\Delta_{\text{preempt}} + \Delta_{\text{ctx}})$, total cycles consumed before dispatching runnable cell $c$ are bounded by $\sum_{j \ne c} (Q_j + \Delta_{\text{preempt}}) + |A_k|\Delta_{\text{ctx}} \le P_k - Q_c$, so dispatch latency from replenishment is $\le P_k$. Across replenishment, latency from `Throttled` to next run is $< 2 P_k$. | **SPARK Proved** (`Theorem_Bounded_Dispatch_Window` algebraic bound) + **TLC Model-Checked** (bounded-period dispatch counter invariant `BoundedDispatchLatencyInvariant`). |
| **P9** | **Fault containment** | If cell $c$ triggers a Stage-2/NPT violation or unexpected trap on a shared fractional core, **only** $c$ transitions to `Cell_Faulted` / `Sched_Faulted` with DMA quiesced; every sibling cell $c' \ne c$ on the **same** fractional core and on other cores preserves its state, epoch, memory, and CPU budget. | **SPARK Proved** (`Commit_Core_Guest_Exit` & `Trap_Cell_Fault` frame postconditions) + **TLC** (`FractionalFaultContainmentInvariant`) + **QEMU Tested** (faulting neighbour on shared core while sibling cells continue meeting quotas). |
| **P10** | **Restart and scheduling race safety** | `HW_Scrub_And_Load_Cell_Payload` on cell $c$ cannot execute while $c$ is `Sched_Running` or holds an active `Cell_Execution_Lease` on its core; hardware timer preemption guarantees `Wait_For_Cell_Core_Quiesced` terminates even if $c$ was executing an infinite non-yielding loop! | **SPARK Proved** (`Prepare_Verified_Hardware_Reload` requires `Cell_Execution_Quiesced`) + **TLC** (`NoMemoryScrubWhileScheduledInvariant` & `NonCooperativeGuestRestartCompletes` liveness) + **QEMU Tested** (live restart of `cli; jmp .` / `daifset; b .` infinite-loop guest!). |
| **P11** | **No stale execution after cell restart** | Every lease records `Lease_Epoch = Epoch`; any in-flight exit returning after `Begin_Cell_Restart` or `Commit_Verified_Cell_Reload` has `State /= Cell_Running` or `Epoch /= Lease_Epoch` and is dropped without mutating `RT.H`, `Telemetry`, or new-epoch scheduler budget. | **SPARK Proved** (`Commit_Core_Guest_Exit` postcondition) + **TLC** (`NoStaleExecutionAfterRestartInvariant`) + **Host Fuzz Tested**. |
| **P12** | **No arithmetic overflow** | Zero integer overflow, division-by-zero, array out-of-bounds, or range violations across all fixed-point quota, tick delta, replenishment grid, and telemetry calculations (`-gnato` enabled). | **SPARK Proved** (`GNATprove` AoRTE across all verified units, 0 unproved, 0 justified). |
| **P13** | **No unbounded memory allocation** | Zero `new` allocators, zero access-to-object heap types, zero recursion, and fixed compile-time array bounds (`Max_Cells = 104`, `Max_Cores = 16`, `Max_Frames = 256`). | **SPARK Proved** + **RTS Enforced** (`pragma Restrictions (No_Allocators, No_Implicit_Heap_Allocations, No_Secondary_Stack)` / static freestanding ELF `.bss` audit). |
| **P14** | **Correct budget replenishment** | At every replenishment boundary $T_{\text{next}}$, $\forall c \in A_k:\; B'_c = Q_c \land U'_c = 0$, `Throttled` $\to$ `Runnable`, `Stopped`/`Faulted` stay unscheduled, and $T'_{\text{next}} - T'_{\text{start}} = P_k$ aligned to the phase-locked grid. | **SPARK Proved** (`Replenish_If_Due` postconditions) + **TLC** (`CorrectReplenishmentInvariant`). |
| **P15** | **Independent lifecycle management** | Starting, stopping, faulting, restarting, or live-upgrading (`v1 -> v2` with persistent arena) cell $c$ on a shared fractional core leaves every sibling cell $c' \ne c$ on that same core and all other cores completely unmodified (`Cells(c') = Cells'Old(c')`, `Epoch(c') = Epoch'Old(c')`). | **SPARK Proved** (`NakedHyper_Lifecycle`, `NakedHyper_Sched`, `NakedHyper_Runtime_Core` frame conditions) + **TLC** + **QEMU Tested**. |

---

## 5. Extended Hardware Trust Assumptions (`H12–H15`) & Explicit Non-Claims

Extending `H1–H11` in [HARDWARE_TRUST_CONTRACTS.md](HARDWARE_TRUST_CONTRACTS.md) (**note:** `H10` is now discharged for bounded preemption by `H12`!):

- **H12 (Hardware Preemption Timer Delivery & Bounded Silicon Latency):**
  - On ARMv8-A EL2, when `GICD`/`GICC` enable PPI 26, `HCR_EL2.IMO = 1`, and `CNTHP_TVAL_EL2 = \tau`, `CNTHP_CTL_EL2 = 1`, the processor traps from EL1 to `VBAR_EL2` Lower-EL IRQ within $\tau + \Delta_{\text{preempt}}$ counter ticks regardless of EL1 `PSTATE.DAIF`.
  - On x86-64 AMD-V SVM, when `VMCB.INTERCEPT_INTR = 1`, `VMCB.V_INTR_MASKING = 1`, Host `RFLAGS.IF = 1` at `VMRUN`, and the Local APIC One-Shot Timer is armed for $\tau_{\text{apic}}$ ticks, the processor exits guest mode with `#VMEXIT (VMEXIT_INTR = 0x60)` within $\tau + \Delta_{\text{preempt}}$ TSC ticks regardless of Guest `RFLAGS.IF`.
- **H13 (Monotonic Counter Rate Stability):** `CNTPCT_EL0` (`CNTFRQ_EL0`) and invariant `RDTSC` advance monotonically at the calibrated frequency $f_{\text{hz}}$ without backward jumps on a given physical core.
- **H14 (Architectural Context Completeness):** `VMRUN` + `VMSAVE`/`VMLOAD` + `FXSAVE64`/`FXRSTOR64` (x86-64) and `nh_el2_run_guest` GPR/EL1-sysreg/NEON save-restore (ARM64) cover all guest-modifiable architectural registers enabled by hypervisor feature masks (`CPTR_EL2`, `CR4`).
- **H15 (ASID / VMID TLB Tagging & Flush Semantics):** `tlbi vmalls12e1` (ARM64) and `VMCB.TLB_CONTROL` flush (x86-64) invalidate any prior guest translations before subsequent guest instruction fetch/load.

### Explicit Non-Claims (Epistemic Honesty)
1. **No claim of formal proof over physical worst-case execution time (WCET) or microarchitectural timing:** SPARK and TLA+ prove the **logical tick-accounting inequalities** ($U_c \le Q_c + \Delta_{\text{preempt}}$) parameterized by $\Delta_{\text{preempt}}$ and $\Delta_{\text{ctx}}$. Actual cycle values of $\Delta_{\text{preempt}}$ and $\Delta_{\text{ctx}}$, LLC cache contention, memory-bus bandwidth interference, and QEMU TCG host-OS scheduling jitter are **empirically measured**, not formally proved.
2. **QEMU TCG vs. Physical Silicon:** All automated CI and local benchmark executions run under QEMU software emulation (TCG), where host OS scheduling introduces millisecond-scale emulation jitter absent on bare-metal silicon. All reports explicitly label QEMU TCG functional/emulated measurements separately from physical hardware behavior.

---

## 6. Acceptance Criteria

1. **GNATprove Gate:** 0 unproved VCs, 0 justified VCs, 0 `pragma Assume`, 0 `pragma Annotate (GNATprove, ...)` across all verified units (including `NakedHyper_Sched`) in **both** `production` and `diagnostic` profiles.
2. **Mutation Testing Gate:** All existing mutations (`M1–M8`) plus new scheduler & core-sharing mutations (`M9` quota overcommit admission leak, `M10` strict-mode budget theft / unauthorized increase, `M11` preemption intercept omitted in VMCB / `HCR_EL2`, `M12` cross-mode dedicated core sharing violation) are caught at their exact expected contracts after clean unmutated control proofs.
3. **TLA+ TLC Gate:** Exhaustive model-checking of all existing specs plus `TemporalPartitioningAndPreemption.tla` passes with 0 safety or temporal liveness violations.
4. **Assembly ISA SMT Gate:** Disassembled production `.o` proofs (`T01–T06`) pass `unsat` (and negative sabotage checks return `sat`), covering the updated `HCR_EL2.IMO = 1` / Lower-EL IRQ preemption exit path and `VMCB` / `svm_lowlevel.S` world-switch register preservation.
5. **`tcb-minimization` Gate:** Zero unbudgeted TCB expansion, zero `-gnatp`, zero embedded private keys, and gate self-test passing.
6. **Host & Unmocked Bare-Metal QEMU Suites (`ARM64 EL2` & `x86-64 AMD-V SVM`):**
   - Dedicated Mode backwards compatibility (100% of existing production, diagnostic, and 25-cycle concurrent restart stress tests pass).
   - Non-cooperative infinite-loop guest (`msr daifset, #15; b .` on ARM64 and `cli; jmp .` on x86-64) preempted deterministically by hardware timer, sharing a single physical core fairly with sibling cells and restarting cleanly without `-SIGNED_ERR RESOURCE_BUSY`.
   - Fractional allocation matrix (`1×1.0`, `2×0.5`, `5×0.2`, `10×0.1`, `100×0.01`, mixed `0.50/0.10/0.20 + 0.05 reserve`, simultaneous dedicated + fractional cores, noisy neighbour, crash/independent restart, interrupt-heavy, budget exhaustion/replenishment, long-duration drift) executed reproducibly with raw JSON + markdown reports.
