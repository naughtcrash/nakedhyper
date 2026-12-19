-------------- MODULE TemporalPartitioningAndPreemption --------------
\* Deterministic Temporal Partitioning, Fixed-Point CPU-Budget Enforcement,
\* Hardware-Enforced Non-Cooperative Preemption & Lifecycle Race Model.
\*
\* Direct Action-to-SPARK Traceability:
\*   - DispatchStrictCell      <-> NakedHyper_Sched.Dispatch_Next_Cell (Pass 1: guaranteed quota)
\*                                 + NakedHyper_Runtime_Core.Acquire_Core_Guest_Lease
\*   - DispatchSlackCell       <-> NakedHyper_Sched.Dispatch_Next_Cell (Pass 2: optional work-conserving slack)
\*   - HardwareTimerPreempt    <-> NakedHyper_HW.HW_Run_Guest_Quantum (CNTHP_EL2 / LAPIC Timer IRQ exit)
\*                                 + NakedHyper_Sched.Commit_Executed_Slice
\*                                 + NakedHyper_Runtime_Core.Commit_Core_Guest_Exit
\*   - CooperativeYieldOrBlock <-> Exit_Hypercall (HC_Heartbeat_Poll / HC_Sched_Yield / NakedBus block)
\*                                 + NakedHyper_Sched.Commit_Executed_Slice
\*   - WakeBlockedCell         <-> NakedHyper_Sched.Wake_Blocked_Cell
\*   - GuestStage2Fault        <-> Exit_Stage2_Violation + Trap_Cell_Fault + NakedHyper_Sched.Fault_Cell
\*   - IdleToPeriodBoundary    <-> AP_Cell_Worker idle wait when strict runnable set is empty
\*   - ReplenishPeriod         <-> NakedHyper_Sched.Replenish_If_Due (phase-locked periodic replenishment)
\*   - CtrlBeginRestart        <-> Authorize_Signed_Control_Frame (Op_Begin_Restart) + NakedHyper_Sched.Stop_Cell
\*   - CtrlStartScrubReload    <-> Wait_For_Cell_Core_Quiesced + Prepare_Verified_Hardware_Reload
\*                                 + HW_Scrub_And_Load_Cell_Payload
\*   - CtrlCommitReload        <-> Finalize_Verified_Hardware_Reload + NakedHyper_Sched.Activate_Cell
EXTENDS Naturals, FiniteSets

CONSTANTS
    Cells,          \* e.g. {1, 2} sharing a single physical core in Mode_Fractional
    PeriodTicks,    \* e.g. 5 ticks
    Quota1,         \* e.g. 2 ticks (0.40 CPU)
    Quota2,         \* e.g. 2 ticks (0.40 CPU)
    HypReserve,     \* e.g. 1 tick  (0.20 CPU) -> Quota1 + Quota2 + HypReserve <= PeriodTicks
    MaxOverrun,     \* e.g. 1 tick  (hardware preemption latency bound Delta_preempt)
    MaxEpoch        \* e.g. 3

ASSUME
    /\ Cells = {1, 2}
    /\ Quota1 >= 1 /\ Quota2 >= 1 /\ HypReserve >= 0
    /\ Quota1 + Quota2 + HypReserve <= PeriodTicks
    /\ MaxOverrun >= 0

Quota(c) == IF c = 1 THEN Quota1 ELSE Quota2
Other(c) == IF c = 1 THEN 2 ELSE 1
Min(a, b) == IF a <= b THEN a ELSE b

LifecycleStates == {"Running", "Faulted", "Restarting"}
SchedStates     == {"Runnable", "Running", "Blocked", "Throttled", "Stopped", "Faulted"}

VARIABLES
    workConserving, \* BOOLEAN: FALSE = Strict quota mode (default), TRUE = Work-conserving slack mode
    lifecycleState, \* [Cells -> LifecycleStates]
    schedState,     \* [Cells -> SchedStates]
    cellEpoch,      \* [Cells -> 1..MaxEpoch]
    ramEpoch,       \* [Cells -> 0..MaxEpoch] (0 = physical frames actively being scrubbed)
    dmaEnabled,     \* [Cells -> BOOLEAN]
    codeScrubbed,   \* [Cells -> BOOLEAN]
    remBudget,      \* [Cells -> 0..PeriodTicks]
    consumedStrict, \* [Cells -> 0..(PeriodTicks + MaxOverrun)]
    consumedSlack,  \* [Cells -> 0..PeriodTicks]
    activeCell,     \* Cells \cup {0} (currently executing cell on this physical core)
    activeOnSlack,  \* BOOLEAN (TRUE iff activeCell is running a work-conserving slack slice)
    leaseEpoch,     \* 0..MaxEpoch (epoch bound into active execution lease)
    armedQuantum,   \* 0..PeriodTicks (hardware timer quantum armed before world switch)
    lastDispatched, \* Cells \cup {0} (deterministic round-robin cursor)
    periodClock,    \* 0..(PeriodTicks + 2 * MaxOverrun)
    nonCooperative, \* [Cells -> BOOLEAN] (adversarial guest spinning with guest IRQs masked)
    ctrlScrubTarget \* Cells \cup {0} (non-zero while Core 0 holds lock & scrubs cell RAM)

vars == <<workConserving, lifecycleState, schedState, cellEpoch, ramEpoch,
          dmaEnabled, codeScrubbed, remBudget, consumedStrict, consumedSlack,
          activeCell, activeOnSlack, leaseEpoch, armedQuantum, lastDispatched,
          periodClock, nonCooperative, ctrlScrubTarget>>

EligibleStrict(c) ==
    /\ lifecycleState[c] = "Running"
    /\ schedState[c] = "Runnable"
    /\ remBudget[c] > 0

NextStrictRR(c) ==
    /\ EligibleStrict(c)
    /\ (lastDispatched /= c \/ ~EligibleStrict(Other(c)))

EligibleSlack(c) ==
    /\ workConserving = TRUE
    /\ ~\E x \in Cells : EligibleStrict(x)
    /\ lifecycleState[c] = "Running"
    /\ schedState[c] = "Throttled"
    /\ remBudget[c] = 0
    /\ periodClock + HypReserve < PeriodTicks

NextSlackRR(c) ==
    /\ EligibleSlack(c)
    /\ (lastDispatched /= c \/ ~EligibleSlack(Other(c)))

Init ==
    /\ workConserving  \in {FALSE, TRUE}          \* Exhaustively checks BOTH Strict and Work-Conserving modes!
    /\ nonCooperative  \in [Cells -> BOOLEAN]     \* Exhaustively checks ALL 4 cooperative / non-cooperative pairings!
    /\ lifecycleState  = [c \in Cells |-> "Running"]
    /\ schedState      = [c \in Cells |-> "Runnable"]
    /\ cellEpoch       = [c \in Cells |-> 1]
    /\ ramEpoch        = [c \in Cells |-> 1]
    /\ dmaEnabled      = [c \in Cells |-> TRUE]
    /\ codeScrubbed    = [c \in Cells |-> TRUE]
    /\ remBudget       = [c \in Cells |-> Quota(c)]
    /\ consumedStrict  = [c \in Cells |-> 0]
    /\ consumedSlack   = [c \in Cells |-> 0]
    /\ activeCell      = 0
    /\ activeOnSlack   = FALSE
    /\ leaseEpoch      = 0
    /\ armedQuantum    = 0
    /\ lastDispatched  = 0
    /\ periodClock     = 0
    /\ ctrlScrubTarget = 0

\* ---------------------------------------------------------------------------
\* 1. Per-Core Deterministic Temporal Scheduler Dispatch Actions
\* ---------------------------------------------------------------------------
DispatchStrictCell(c) ==
    /\ ctrlScrubTarget = 0
    /\ activeCell = 0
    /\ periodClock < PeriodTicks
    /\ NextStrictRR(c)
    /\ activeCell'     = c
    /\ activeOnSlack'  = FALSE
    /\ leaseEpoch'     = cellEpoch[c]
    /\ armedQuantum'   = remBudget[c]
    /\ schedState'     = [schedState EXCEPT ![c] = "Running"]
    /\ lastDispatched' = c
    /\ UNCHANGED <<workConserving, lifecycleState, cellEpoch, ramEpoch,
                   dmaEnabled, codeScrubbed, remBudget, consumedStrict,
                   consumedSlack, periodClock, nonCooperative, ctrlScrubTarget>>

DispatchSlackCell(c) ==
    /\ ctrlScrubTarget = 0
    /\ activeCell = 0
    /\ NextSlackRR(c)
    /\ activeCell'     = c
    /\ activeOnSlack'  = TRUE
    /\ leaseEpoch'     = cellEpoch[c]
    /\ armedQuantum'   = 1
    /\ schedState'     = [schedState EXCEPT ![c] = "Running"]
    /\ lastDispatched' = c
    /\ UNCHANGED <<workConserving, lifecycleState, cellEpoch, ramEpoch,
                   dmaEnabled, codeScrubbed, remBudget, consumedStrict,
                   consumedSlack, periodClock, nonCooperative, ctrlScrubTarget>>

\* ---------------------------------------------------------------------------
\* 2. Hardware-Enforced Timer Preemption & Guest Exit Actions
\* ---------------------------------------------------------------------------

\* Hardware preemption timer fires unconditionally even when nonCooperative[c] = TRUE!
HardwareTimerPreempt(c, overrun) ==
    /\ activeCell = c
    /\ overrun \in 0..MaxOverrun
    /\ LET elapsed == armedQuantum + overrun
           newClk  == Min(PeriodTicks + 2 * MaxOverrun, periodClock + elapsed)
       IN
       /\ activeCell'    = 0
       /\ activeOnSlack' = FALSE
       /\ leaseEpoch'    = 0
       /\ armedQuantum'  = 0
       /\ periodClock'   = newClk
       /\ IF lifecycleState[c] /= "Running" \/ cellEpoch[c] /= leaseEpoch THEN
             \* Stale exit after concurrent Begin_Cell_Restart: drop cleanly!
             /\ schedState' = [schedState EXCEPT ![c] =
                                 IF lifecycleState[c] = "Faulted" THEN "Faulted" ELSE "Stopped"]
             /\ UNCHANGED <<remBudget, consumedStrict, consumedSlack>>
          ELSE IF activeOnSlack THEN
             /\ consumedSlack' = [consumedSlack EXCEPT ![c] = Min(PeriodTicks, @ + 1)]
             /\ schedState'    = [schedState    EXCEPT ![c] = "Throttled"]
             /\ UNCHANGED <<remBudget, consumedStrict>>
          ELSE
             \* Guaranteed-budget quantum expired: remaining budget reaches 0 -> Throttled!
             /\ remBudget'      = [remBudget      EXCEPT ![c] = 0]
             /\ consumedStrict' = [consumedStrict EXCEPT ![c] = @ + elapsed]
             /\ schedState'     = [schedState     EXCEPT ![c] = "Throttled"]
             /\ UNCHANGED consumedSlack
       /\ UNCHANGED <<workConserving, lifecycleState, cellEpoch, ramEpoch,
                      dmaEnabled, codeScrubbed, lastDispatched,
                      nonCooperative, ctrlScrubTarget>>

\* Cooperative guest voluntary yield or IPC wait before quantum expiration
CooperativeYieldOrBlock(c, used, doBlock) ==
    /\ activeCell = c
    /\ ~nonCooperative[c]
    /\ ~activeOnSlack
    /\ used \in 1..armedQuantum
    /\ doBlock \in BOOLEAN
    /\ LET newClk == Min(PeriodTicks + 2 * MaxOverrun, periodClock + used)
           newRem == IF used >= remBudget[c] THEN 0 ELSE remBudget[c] - used
       IN
       /\ activeCell'    = 0
       /\ activeOnSlack' = FALSE
       /\ leaseEpoch'    = 0
       /\ armedQuantum'  = 0
       /\ periodClock'   = newClk
       /\ IF lifecycleState[c] /= "Running" \/ cellEpoch[c] /= leaseEpoch THEN
             /\ schedState' = [schedState EXCEPT ![c] =
                                 IF lifecycleState[c] = "Faulted" THEN "Faulted" ELSE "Stopped"]
             /\ UNCHANGED <<remBudget, consumedStrict, consumedSlack>>
          ELSE
             /\ remBudget'      = [remBudget      EXCEPT ![c] = newRem]
             /\ consumedStrict' = [consumedStrict EXCEPT ![c] = @ + used]
             /\ schedState'     = [schedState     EXCEPT ![c] =
                                     IF doBlock THEN "Blocked"
                                     ELSE IF newRem = 0 THEN "Throttled"
                                     ELSE "Runnable"]
             /\ UNCHANGED consumedSlack
       /\ UNCHANGED <<workConserving, lifecycleState, cellEpoch, ramEpoch,
                      dmaEnabled, codeScrubbed, lastDispatched,
                      nonCooperative, ctrlScrubTarget>>

WakeBlockedCell(c) ==
    /\ ctrlScrubTarget = 0
    /\ lifecycleState[c] = "Running"
    /\ schedState[c] = "Blocked"
    /\ schedState' = [schedState EXCEPT ![c] =
                        IF remBudget[c] > 0 THEN "Runnable" ELSE "Throttled"]
    /\ UNCHANGED <<workConserving, lifecycleState, cellEpoch, ramEpoch,
                   dmaEnabled, codeScrubbed, remBudget, consumedStrict,
                   consumedSlack, activeCell, activeOnSlack, leaseEpoch,
                   armedQuantum, lastDispatched, periodClock,
                   nonCooperative, ctrlScrubTarget>>

\* Adversarial guest toggles into or out of non-cooperative infinite loop
SetNonCooperative(c, flag) ==
    /\ nonCooperative[c] /= flag
    /\ nonCooperative' = [nonCooperative EXCEPT ![c] = flag]
    /\ UNCHANGED <<workConserving, lifecycleState, schedState, cellEpoch, ramEpoch,
                   dmaEnabled, codeScrubbed, remBudget, consumedStrict, consumedSlack,
                   activeCell, activeOnSlack, leaseEpoch, armedQuantum,
                   lastDispatched, periodClock, ctrlScrubTarget>>

\* Hardware Stage-2 / NPT memory violation on shared fractional core:
\* Quarantines ONLY faulting cell c; sibling cell Other(c) on same core is untouched!
GuestStage2Fault(c) ==
    /\ ctrlScrubTarget = 0
    /\ activeCell = c
    /\ lifecycleState[c] = "Running"
    /\ cellEpoch[c] = leaseEpoch
    /\ cellEpoch[c] < MaxEpoch
    /\ activeCell'     = 0
    /\ activeOnSlack'  = FALSE
    /\ leaseEpoch'     = 0
    /\ armedQuantum'   = 0
    /\ periodClock'    = Min(PeriodTicks + 2 * MaxOverrun, periodClock + 1)
    /\ lifecycleState' = [lifecycleState EXCEPT ![c] = "Faulted"]
    /\ schedState'     = [schedState     EXCEPT ![c] = "Faulted"]
    /\ dmaEnabled'     = [dmaEnabled     EXCEPT ![c] = FALSE]
    /\ codeScrubbed'   = [codeScrubbed   EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<workConserving, cellEpoch, ramEpoch, remBudget,
                   consumedStrict, consumedSlack, lastDispatched,
                   nonCooperative, ctrlScrubTarget>>

\* ---------------------------------------------------------------------------
\* 3. Idle Advance & Periodic CPU-Budget Replenishment
\* ---------------------------------------------------------------------------
IdleToPeriodBoundary ==
    /\ ctrlScrubTarget = 0
    /\ activeCell = 0
    /\ ~\E c \in Cells : EligibleStrict(c)
    /\ periodClock < PeriodTicks
    /\ periodClock' = PeriodTicks
    /\ UNCHANGED <<workConserving, lifecycleState, schedState, cellEpoch, ramEpoch,
                   dmaEnabled, codeScrubbed, remBudget, consumedStrict, consumedSlack,
                   activeCell, activeOnSlack, leaseEpoch, armedQuantum,
                   lastDispatched, nonCooperative, ctrlScrubTarget>>

ReplenishPeriod ==
    /\ ctrlScrubTarget = 0
    /\ activeCell = 0
    /\ periodClock >= PeriodTicks
    /\ periodClock'    = 0
    /\ remBudget'      = [c \in Cells |-> Quota(c)]
    /\ consumedStrict' = [c \in Cells |-> 0]
    /\ consumedSlack'  = [c \in Cells |-> 0]
    /\ schedState'     = [c \in Cells |->
                            IF lifecycleState[c] = "Running" /\ schedState[c] = "Throttled"
                            THEN "Runnable"
                            ELSE schedState[c]]
    /\ UNCHANGED <<workConserving, lifecycleState, cellEpoch, ramEpoch,
                   dmaEnabled, codeScrubbed, activeCell, activeOnSlack,
                   leaseEpoch, armedQuantum, lastDispatched,
                   nonCooperative, ctrlScrubTarget>>

\* ---------------------------------------------------------------------------
\* 4. Concurrent Independent Cell Restart & Reload on Shared Physical Core
\* ---------------------------------------------------------------------------
CtrlBeginRestart(c) ==
    /\ ctrlScrubTarget = 0
    /\ lifecycleState[c] \in {"Running", "Faulted"}
    /\ cellEpoch[c] < MaxEpoch
    /\ lifecycleState' = [lifecycleState EXCEPT ![c] = "Restarting"]
    /\ dmaEnabled'     = [dmaEnabled     EXCEPT ![c] = FALSE]
    /\ codeScrubbed'   = [codeScrubbed   EXCEPT ![c] = FALSE]
    \* If cell c is NOT currently running in guest mode, immediately mark Stopped;
    \* if activeCell = c, HardwareTimerPreempt will force exit and drop stale lease!
    /\ schedState'     = [schedState     EXCEPT ![c] =
                            IF activeCell = c THEN @ ELSE "Stopped"]
    /\ UNCHANGED <<workConserving, cellEpoch, ramEpoch, remBudget,
                   consumedStrict, consumedSlack, activeCell, activeOnSlack,
                   leaseEpoch, armedQuantum, lastDispatched, periodClock,
                   nonCooperative, ctrlScrubTarget>>

\* Scrubbing physical frames requires target cell c to be quiesced (activeCell /= c)!
CtrlStartScrubReload(c) ==
    /\ ctrlScrubTarget = 0
    /\ lifecycleState[c] = "Restarting"
    /\ activeCell /= c
    /\ ~dmaEnabled[c]
    /\ ctrlScrubTarget' = c
    /\ schedState'      = [schedState EXCEPT ![c] = "Stopped"]
    /\ ramEpoch'        = [ramEpoch   EXCEPT ![c] = 0]
    /\ UNCHANGED <<workConserving, lifecycleState, cellEpoch,
                   dmaEnabled, codeScrubbed, remBudget, consumedStrict,
                   consumedSlack, activeCell, activeOnSlack, leaseEpoch,
                   armedQuantum, lastDispatched, periodClock, nonCooperative>>

CtrlCommitReload(c) ==
    /\ ctrlScrubTarget = c
    /\ lifecycleState[c] = "Restarting"
    /\ activeCell /= c
    /\ cellEpoch[c] < MaxEpoch
    /\ LET nextEp == cellEpoch[c] + 1 IN
       /\ ctrlScrubTarget' = 0
       /\ cellEpoch'       = [cellEpoch      EXCEPT ![c] = nextEp]
       /\ ramEpoch'        = [ramEpoch       EXCEPT ![c] = nextEp]
       /\ codeScrubbed'    = [codeScrubbed   EXCEPT ![c] = TRUE]
       /\ dmaEnabled'      = [dmaEnabled     EXCEPT ![c] = TRUE]
       /\ lifecycleState'  = [lifecycleState EXCEPT ![c] = "Running"]
       /\ remBudget'       = [remBudget      EXCEPT ![c] =
                                IF remBudget[c] > 0 THEN @ ELSE 0]
       /\ schedState'      = [schedState     EXCEPT ![c] =
                                IF remBudget[c] > 0 THEN "Runnable" ELSE "Throttled"]
    /\ UNCHANGED <<workConserving, consumedStrict, consumedSlack, activeCell,
                   activeOnSlack, leaseEpoch, armedQuantum, lastDispatched,
                   periodClock, nonCooperative>>

Next ==
    \/ \E c \in Cells : DispatchStrictCell(c)
    \/ \E c \in Cells : DispatchSlackCell(c)
    \/ \E c \in Cells, ov \in 0..MaxOverrun : HardwareTimerPreempt(c, ov)
    \/ \E c \in Cells, u \in 1..PeriodTicks, b \in BOOLEAN : CooperativeYieldOrBlock(c, u, b)
    \/ \E c \in Cells : WakeBlockedCell(c)
    \/ \E c \in Cells : GuestStage2Fault(c)
    \/ IdleToPeriodBoundary
    \/ ReplenishPeriod
    \/ \E c \in Cells : CtrlBeginRestart(c)
    \/ \E c \in Cells : CtrlStartScrubReload(c)
    \/ \E c \in Cells : CtrlCommitReload(c)

\* Fairness assumptions corresponding to hardware preemption timer delivery (H12),
\* scheduler forward progress, IPC wakeups, and control-plane recovery:
Fairness ==
    /\ \A c \in Cells : WF_vars(\E ov \in 0..MaxOverrun : HardwareTimerPreempt(c, ov))
    /\ \A c \in Cells : SF_vars(DispatchStrictCell(c))
    /\ \A c \in Cells : WF_vars(WakeBlockedCell(c))
    /\ WF_vars(IdleToPeriodBoundary)
    /\ SF_vars(ReplenishPeriod)
    /\ \A c \in Cells : SF_vars(lifecycleState[c] = "Faulted" /\ CtrlBeginRestart(c))
    /\ \A c \in Cells : SF_vars(CtrlStartScrubReload(c))
    /\ \A c \in Cells : WF_vars(CtrlCommitReload(c))

\* ---------------------------------------------------------------------------
\* Formal Safety Invariants (Properties P1..P6, P9..P11, P14, P15)
\* ---------------------------------------------------------------------------
TypeOK ==
    /\ workConserving  \in BOOLEAN
    /\ lifecycleState  \in [Cells -> LifecycleStates]
    /\ schedState      \in [Cells -> SchedStates]
    /\ cellEpoch       \in [Cells -> 1..MaxEpoch]
    /\ ramEpoch        \in [Cells -> 0..MaxEpoch]
    /\ dmaEnabled      \in [Cells -> BOOLEAN]
    /\ codeScrubbed    \in [Cells -> BOOLEAN]
    /\ remBudget       \in [Cells -> 0..PeriodTicks]
    /\ consumedStrict  \in [Cells -> 0..(PeriodTicks + MaxOverrun)]
    /\ consumedSlack   \in [Cells -> 0..PeriodTicks]
    /\ activeCell      \in Cells \cup {0}
    /\ activeOnSlack   \in BOOLEAN
    /\ leaseEpoch      \in 0..MaxEpoch
    /\ armedQuantum    \in 0..PeriodTicks
    /\ lastDispatched  \in Cells \cup {0}
    /\ periodClock     \in 0..(PeriodTicks + 2 * MaxOverrun)
    /\ nonCooperative  \in [Cells -> BOOLEAN]
    /\ ctrlScrubTarget \in Cells \cup {0}

\* P1 & P14: CPU-budget conservation & valid replenishment bounds
BudgetConservationInvariant ==
    /\ Quota1 + Quota2 + HypReserve <= PeriodTicks
    /\ \A c \in Cells :
        /\ remBudget[c] <= Quota(c)
        /\ (remBudget[c] > 0 => remBudget[c] + consumedStrict[c] = Quota(c))
    /\ remBudget[1] + remBudget[2] + HypReserve <= PeriodTicks

\* P2 & P3: Strict quota enforcement & bounded budget overrun (<= Quota + MaxOverrun)
StrictQuotaAndBoundedOverrunInvariant ==
    /\ \A c \in Cells :
        /\ consumedStrict[c] <= Quota(c) + MaxOverrun
        /\ (consumedStrict[c] >= Quota(c) => remBudget[c] = 0)
        /\ (~workConserving => (consumedSlack[c] = 0 /\ ~activeOnSlack))
        /\ ((~workConserving /\ activeCell = c) => remBudget[c] > 0)
        /\ (schedState[c] = "Runnable" => remBudget[c] > 0)

\* P4: At most one cell executes on the physical core at any instant
SingleCellPerCoreInvariant ==
    /\ (activeCell = 0 => (\A c \in Cells : schedState[c] /= "Running"))
    /\ (activeCell \in Cells =>
          /\ schedState[activeCell] = "Running"
          /\ schedState[Other(activeCell)] /= "Running")

\* P5, P6, P10, P11: Spatial/RAM integrity across context switches & restart race freedom
ContextSwitchAndRestartSafetyInvariant ==
    /\ (ctrlScrubTarget \in Cells =>
          /\ activeCell /= ctrlScrubTarget
          /\ schedState[ctrlScrubTarget] = "Stopped"
          /\ lifecycleState[ctrlScrubTarget] = "Restarting"
          /\ ~dmaEnabled[ctrlScrubTarget])
    /\ (activeCell \in Cells =>
          /\ leaseEpoch >= 1
          /\ (lifecycleState[activeCell] = "Running" =>
                /\ ramEpoch[activeCell] = leaseEpoch
                /\ ramEpoch[activeCell] = cellEpoch[activeCell]
                /\ codeScrubbed[activeCell] = TRUE))

\* P9 & P15: Fault containment & lifecycle-scheduler state coupling on shared core
FaultContainmentAndLifecycleCouplingInvariant ==
    \A c \in Cells :
        /\ (lifecycleState[c] = "Faulted" =>
              (schedState[c] = "Faulted" /\ activeCell /= c /\ ~dmaEnabled[c]))
        /\ (lifecycleState[c] = "Restarting" =>
              (~dmaEnabled[c] /\ (activeCell /= c => schedState[c] = "Stopped")))
        /\ (dmaEnabled[c] => lifecycleState[c] = "Running")

\* ---------------------------------------------------------------------------
\* Temporal Liveness Properties (P7, P10, Non-Cooperative Preemption)
\* ---------------------------------------------------------------------------

\* Even a non-cooperative infinite-loop guest is ALWAYS preempted by the hardware timer:
NonCooperativePreemptionLiveness ==
    [](activeCell /= 0 => <>(activeCell = 0))

\* P7: Every admitted live cell on a shared core eventually executes (zero starvation):
StarvationFreedomLiveness ==
    \A c \in Cells :
        []((lifecycleState[c] = "Running" /\ schedState[c] \in {"Runnable", "Throttled"})
           => <>(schedState[c] = "Running" \/ lifecycleState[c] /= "Running"))

\* P10 & P15: Faulted or restarting cells recover even on a shared core with non-cooperative peers:
SharedCoreRestartRecoveryLiveness ==
    \A c \in Cells :
        [](lifecycleState[c] \in {"Faulted", "Restarting"} => <>(lifecycleState[c] = "Running"))

Spec ==
    /\ Init
    /\ [][Next]_vars
    /\ Fairness

=============================================================================
