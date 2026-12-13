------------------- MODULE MultiCoreRestartAndExecution -------------------
\* Multi-Core SMP Concurrency, Guest Execution Lease, Stale Exit, DMA Quiesce &
\* Live Upgrade Atomicity Model for NakedHyper.
\*
\* Direct Action-to-SPARK Traceability:
\*   - WorkerAcquireLease   <-> HW_Spin_Lock + NakedHyper_Runtime_Core.Acquire_Guest_Step_Lease + HW_Spin_Unlock
\*   - WorkerGuestExit      <-> NakedHyper_HW.HW_Run_Guest_Step (executes WITHOUT spinlock held!)
\*   - WorkerCommitExit     <-> HW_Spin_Lock + NakedHyper_Runtime_Core.Commit_Guest_Step_Exit + HW_Spin_Unlock
\*   - CtrlBeginRestart     <-> HW_Spin_Lock + Authorize_Signed_Control_Frame (Op_Begin_Restart) + HW_Spin_Unlock
\*   - CtrlConfirmQuiesced  <-> NakedHyper_Runtime.Wait_For_Cell_Core_Quiesced (+SIGNED_OK ack)
\*   - CtrlStartScrubLoad   <-> HW_Spin_Lock + Prepare_Verified_Hardware_Reload + HW_Scrub_And_Load_Cell_Payload
\*   - CtrlCommitUpgrade    <-> Finalize_Verified_Hardware_Reload + Commit_Verified_Cell_Reload + HW_Spin_Unlock
\*   - CtrlAbortBadUpgrade  <-> Finalize_Verified_Hardware_Reload failure path (fail-closed) + HW_Spin_Unlock
EXTENDS Naturals, FiniteSets

CONSTANTS
    Cells,
    MaxEpoch,
    MaxNonce

CellStates == {"Running", "Faulted", "Restarting"}
CorePhases == {"Idle", "InGuestStep", "ExitedPendingCommit"}
ExitKinds  == {"None", "Hypercall", "Stage2Fault"}
CtrlPhases == {"Idle", "WaitingQuiesce", "QuiescedAcked", "ScrubbingRAM"}

VARIABLES
    lockHeldByCtrl, \* BOOLEAN: True while Core 0 holds HW_Spin_Lock across RAM scrub/load
    cellState,      \* [Cells -> CellStates]
    cellEpoch,      \* [Cells -> 1..MaxEpoch]
    ramEpoch,       \* [Cells -> 0..MaxEpoch] (0 = being scrubbed/unverified, e = verified epoch image)
    dmaEnabled,     \* [Cells -> BOOLEAN]
    codeScrubbed,   \* [Cells -> BOOLEAN]
    leaseActive,    \* [Cells -> BOOLEAN] (RT.Leases(c).Active)
    corePhase,      \* [Cells -> CorePhases]
    coreLeaseEpoch, \* [Cells -> 0..MaxEpoch]
    coreExitKind,   \* [Cells -> ExitKinds]
    lastNonce,      \* 0..MaxNonce (monotonic anti-replay control nonce)
    prevNonce,      \* 0..MaxNonce
    ctrlPhase,      \* CtrlPhases
    ctrlTarget      \* Cells \cup {0}

vars == <<lockHeldByCtrl, cellState, cellEpoch, ramEpoch, dmaEnabled,
          codeScrubbed, leaseActive, corePhase, coreLeaseEpoch, coreExitKind,
          lastNonce, prevNonce, ctrlPhase, ctrlTarget>>

\* Bounded model nonce accounting so every non-running cell in the finite state
\* space retains enough nonces (<= MaxNonce) for recovery to complete.
FaultedCells == {x \in Cells : cellState[x] = "Faulted"}
PendingReloadNonce == IF ctrlPhase \in {"WaitingQuiesce", "QuiescedAcked"} THEN 1 ELSE 0
ReservedNonces == (2 * Cardinality(FaultedCells)) + PendingReloadNonce

Init ==
    /\ lockHeldByCtrl = FALSE
    /\ cellState      = [c \in Cells |-> "Running"]
    /\ cellEpoch      = [c \in Cells |-> 1]
    /\ ramEpoch       = [c \in Cells |-> 1]
    /\ dmaEnabled     = [c \in Cells |-> TRUE]
    /\ codeScrubbed   = [c \in Cells |-> TRUE]
    /\ leaseActive    = [c \in Cells |-> FALSE]
    /\ corePhase      = [c \in Cells |-> "Idle"]
    /\ coreLeaseEpoch = [c \in Cells |-> 0]
    /\ coreExitKind   = [c \in Cells |-> "None"]
    /\ lastNonce      = 0
    /\ prevNonce      = 0
    /\ ctrlPhase      = "Idle"
    /\ ctrlTarget     = 0

\* ---------------------------------------------------------------------------
\* Dedicated Guest Core Worker Actions (AP_Cell_Worker on Core c)
\* ---------------------------------------------------------------------------
WorkerAcquireLease(c) ==
    /\ ~lockHeldByCtrl
    /\ corePhase[c] = "Idle"
    /\ ~leaseActive[c]
    /\ cellState[c] = "Running"
    /\ leaseActive'    = [leaseActive    EXCEPT ![c] = TRUE]
    /\ corePhase'      = [corePhase      EXCEPT ![c] = "InGuestStep"]
    /\ coreLeaseEpoch' = [coreLeaseEpoch EXCEPT ![c] = cellEpoch[c]]
    /\ coreExitKind'   = [coreExitKind   EXCEPT ![c] = "None"]
    /\ UNCHANGED <<lockHeldByCtrl, cellState, cellEpoch, ramEpoch,
                   dmaEnabled, codeScrubbed, lastNonce, prevNonce,
                   ctrlPhase, ctrlTarget>>

\* Executes in hardware EL1h / VMRUN WITHOUT spinlock held (can interleave with Core 0!)
WorkerGuestExit(c, exitKind) ==
    /\ corePhase[c] = "InGuestStep"
    /\ exitKind \in {"Hypercall", "Stage2Fault"}
    /\ corePhase'    = [corePhase    EXCEPT ![c] = "ExitedPendingCommit"]
    /\ coreExitKind' = [coreExitKind EXCEPT ![c] = exitKind]
    /\ UNCHANGED <<lockHeldByCtrl, cellState, cellEpoch, ramEpoch,
                   dmaEnabled, codeScrubbed, leaseActive, coreLeaseEpoch,
                   lastNonce, prevNonce, ctrlPhase, ctrlTarget>>

WorkerCommitExit(c) ==
    /\ ~lockHeldByCtrl
    /\ corePhase[c] = "ExitedPendingCommit"
    /\ leaseActive[c] = TRUE
    /\ leaseActive'  = [leaseActive  EXCEPT ![c] = FALSE]
    /\ corePhase'    = [corePhase    EXCEPT ![c] = "Idle"]
    /\ coreExitKind' = [coreExitKind EXCEPT ![c] = "None"]
    /\ IF cellState[c] /= "Running" \/ cellEpoch[c] /= coreLeaseEpoch[c] THEN
          \* Stale exit from prior epoch or after Begin_Cell_Restart: dropped cleanly!
          UNCHANGED <<cellState, cellEpoch, ramEpoch, dmaEnabled, codeScrubbed>>
       ELSE IF coreExitKind[c] = "Stage2Fault" THEN
          /\ IF cellEpoch[c] < MaxEpoch /\ lastNonce + ReservedNonces + 2 <= MaxNonce THEN
                /\ cellState'    = [cellState    EXCEPT ![c] = "Faulted"]
                /\ dmaEnabled'   = [dmaEnabled   EXCEPT ![c] = FALSE]
                /\ codeScrubbed' = [codeScrubbed EXCEPT ![c] = FALSE]
                /\ UNCHANGED <<cellEpoch, ramEpoch>>
             ELSE
                UNCHANGED <<cellState, cellEpoch, ramEpoch, dmaEnabled, codeScrubbed>>
       ELSE
          \* Valid current-epoch hypercall
          UNCHANGED <<cellState, cellEpoch, ramEpoch, dmaEnabled, codeScrubbed>>
    /\ UNCHANGED <<lockHeldByCtrl, coreLeaseEpoch, lastNonce, prevNonce,
                   ctrlPhase, ctrlTarget>>

\* ---------------------------------------------------------------------------
\* Core 0 Control-Plane Signed Restart & Live Upgrade Actions
\* ---------------------------------------------------------------------------
CtrlBeginRestart(c, nonce) ==
    /\ ~lockHeldByCtrl
    /\ ctrlPhase = "Idle"
    /\ nonce > lastNonce
    /\ cellEpoch[c] < MaxEpoch
    /\ cellState[c] \in {"Running", "Faulted"}
    /\ IF cellState[c] = "Faulted" THEN
          nonce + (2 * Cardinality(FaultedCells)) - 1 <= MaxNonce
       ELSE
          nonce + (2 * Cardinality(FaultedCells)) + 1 <= MaxNonce
    /\ prevNonce'    = lastNonce
    /\ lastNonce'    = nonce
    /\ cellState'    = [cellState    EXCEPT ![c] = "Restarting"]
    /\ dmaEnabled'   = [dmaEnabled   EXCEPT ![c] = FALSE]
    /\ codeScrubbed' = [codeScrubbed EXCEPT ![c] = FALSE]
    /\ ctrlPhase'    = "WaitingQuiesce"
    /\ ctrlTarget'   = c
    /\ UNCHANGED <<lockHeldByCtrl, cellEpoch, ramEpoch, leaseActive,
                   corePhase, coreLeaseEpoch, coreExitKind>>

\* Wait_For_Cell_Core_Quiesced: releases lock between polls until target AP core exits step
CtrlConfirmQuiesced ==
    /\ ~lockHeldByCtrl
    /\ ctrlPhase = "WaitingQuiesce"
    /\ ctrlTarget \in Cells
    /\ ~leaseActive[ctrlTarget]
    /\ ctrlPhase' = "QuiescedAcked"
    /\ UNCHANGED <<lockHeldByCtrl, cellState, cellEpoch, ramEpoch,
                   dmaEnabled, codeScrubbed, leaseActive, corePhase,
                   coreLeaseEpoch, coreExitKind, lastNonce, prevNonce, ctrlTarget>>

\* Phase 1 of Op_Complete_Reload: acquires spinlock, verifies quiescence, scrubs 2 MiB frames
CtrlStartScrubLoad(nonce) ==
    /\ ~lockHeldByCtrl
    /\ ctrlPhase = "QuiescedAcked"
    /\ ctrlTarget \in Cells
    /\ nonce > lastNonce
    /\ nonce + (2 * Cardinality(FaultedCells)) <= MaxNonce
    /\ cellState[ctrlTarget] = "Restarting"
    /\ ~leaseActive[ctrlTarget]
    /\ ~dmaEnabled[ctrlTarget]
    /\ lockHeldByCtrl' = TRUE
    /\ prevNonce'      = lastNonce
    /\ lastNonce'      = nonce
    /\ ramEpoch'       = [ramEpoch EXCEPT ![ctrlTarget] = 0] \* Physical RAM actively scrubbed!
    /\ ctrlPhase'      = "ScrubbingRAM"
    /\ UNCHANGED <<cellState, cellEpoch, dmaEnabled, codeScrubbed,
                   leaseActive, corePhase, coreLeaseEpoch, coreExitKind, ctrlTarget>>

\* Phase 2a of Op_Complete_Reload: post-load SHA-256 matches manifest -> commit new epoch & boot!
CtrlCommitUpgrade ==
    /\ lockHeldByCtrl
    /\ ctrlPhase = "ScrubbingRAM"
    /\ ctrlTarget \in Cells
    /\ cellEpoch[ctrlTarget] < MaxEpoch
    /\ LET nextEp == cellEpoch[ctrlTarget] + 1 IN
       /\ ramEpoch'       = [ramEpoch     EXCEPT ![ctrlTarget] = nextEp]
       /\ codeScrubbed'   = [codeScrubbed EXCEPT ![ctrlTarget] = TRUE]
       /\ cellEpoch'      = [cellEpoch    EXCEPT ![ctrlTarget] = nextEp]
       /\ cellState'      = [cellState    EXCEPT ![ctrlTarget] = "Running"]
       /\ dmaEnabled'     = [dmaEnabled   EXCEPT ![ctrlTarget] = TRUE]
       /\ lockHeldByCtrl' = FALSE
       /\ ctrlPhase'      = "Idle"
       /\ ctrlTarget'     = 0
    /\ UNCHANGED <<leaseActive, corePhase, coreLeaseEpoch, coreExitKind,
                   lastNonce, prevNonce>>

\* Phase 2b of Op_Complete_Reload: post-load SHA-256 mismatch -> fail closed in Restarting!
CtrlAbortBadUpgrade ==
    /\ lockHeldByCtrl
    /\ ctrlPhase = "ScrubbingRAM"
    /\ ctrlTarget \in Cells
    /\ lastNonce + (2 * Cardinality(FaultedCells)) + 1 <= MaxNonce
    /\ codeScrubbed'   = [codeScrubbed EXCEPT ![ctrlTarget] = FALSE]
    /\ dmaEnabled'     = [dmaEnabled   EXCEPT ![ctrlTarget] = FALSE]
    /\ lockHeldByCtrl' = FALSE
    /\ ctrlPhase'      = "QuiescedAcked"
    /\ UNCHANGED <<cellState, cellEpoch, ramEpoch, leaseActive, corePhase,
                   coreLeaseEpoch, coreExitKind, lastNonce, prevNonce, ctrlTarget>>

Next ==
    \/ \E c \in Cells : WorkerAcquireLease(c)
    \/ \E c \in Cells, k \in {"Hypercall", "Stage2Fault"} : WorkerGuestExit(c, k)
    \/ \E c \in Cells : WorkerCommitExit(c)
    \/ \E c \in Cells, n \in 1..MaxNonce : CtrlBeginRestart(c, n)
    \/ CtrlConfirmQuiesced
    \/ \E n \in 1..MaxNonce : CtrlStartScrubLoad(n)
    \/ CtrlCommitUpgrade
    \/ CtrlAbortBadUpgrade

\* Per-core weak/strong fairness assumptions preventing scheduler starvation
Fairness ==
    /\ \A c \in Cells : WF_vars(\E k \in {"Hypercall", "Stage2Fault"} : WorkerGuestExit(c, k))
    /\ \A c \in Cells : SF_vars(WorkerCommitExit(c))
    /\ \A c \in Cells :
          SF_vars(cellState[c] = "Faulted" /\ ctrlPhase = "Idle"
                  /\ lastNonce < MaxNonce /\ CtrlBeginRestart(c, lastNonce + 1))
    /\ SF_vars(CtrlConfirmQuiesced)
    /\ SF_vars(ctrlPhase = "QuiescedAcked" /\ lastNonce < MaxNonce
               /\ CtrlStartScrubLoad(lastNonce + 1))
    /\ WF_vars(CtrlCommitUpgrade)

\* ---------------------------------------------------------------------------
\* Safety & Liveness Properties
\* ---------------------------------------------------------------------------
TypeOK ==
    /\ lockHeldByCtrl \in BOOLEAN
    /\ cellState      \in [Cells -> CellStates]
    /\ cellEpoch      \in [Cells -> 1..MaxEpoch]
    /\ ramEpoch       \in [Cells -> 0..MaxEpoch]
    /\ dmaEnabled     \in [Cells -> BOOLEAN]
    /\ codeScrubbed   \in [Cells -> BOOLEAN]
    /\ leaseActive    \in [Cells -> BOOLEAN]
    /\ corePhase      \in [Cells -> CorePhases]
    /\ coreLeaseEpoch \in [Cells -> 0..MaxEpoch]
    /\ coreExitKind   \in [Cells -> ExitKinds]
    /\ lastNonce      \in 0..MaxNonce
    /\ prevNonce      \in 0..MaxNonce
    /\ ctrlPhase      \in CtrlPhases
    /\ ctrlTarget     \in Cells \cup {0}

\* CRITICAL RACE-FREEDOM INVARIANT (Fixes Baseline Defect B-1):
\* Physical memory / VMCB scrubbing NEVER overlaps active guest execution or active DMA!
NoMemoryScrubWhileGuestExecutingInvariant ==
    (ctrlPhase = "ScrubbingRAM") =>
        /\ ctrlTarget \in Cells
        /\ corePhase[ctrlTarget] = "Idle"
        /\ ~leaseActive[ctrlTarget]
        /\ ~dmaEnabled[ctrlTarget]
        /\ cellState[ctrlTarget] = "Restarting"

\* Guest core in EL1h/VMRUN ONLY ever executes verified RAM matching its lease epoch!
GuestNeverExecutesScrubbedOrMismatchedRAMInvariant ==
    \A c \in Cells :
        (corePhase[c] = "InGuestStep") =>
            /\ leaseActive[c] = TRUE
            /\ ramEpoch[c] = coreLeaseEpoch[c]
            /\ ramEpoch[c] >= 1

\* Restart acknowledgement (+SIGNED_OK on Begin_Restart) is NEVER stale:
RestartAckImpliesQuiescedInvariant ==
    (ctrlPhase = "QuiescedAcked") =>
        /\ ctrlTarget \in Cells
        /\ cellState[ctrlTarget] = "Restarting"
        /\ ~leaseActive[ctrlTarget]
        /\ corePhase[ctrlTarget] = "Idle"
        /\ ~dmaEnabled[ctrlTarget]

\* Running cell ALWAYS has verified RAM matching cellEpoch, scrubbed code, and active lease bound
RunningCellIntegrityInvariant ==
    \A c \in Cells :
        /\ (cellState[c] = "Running" =>
              (ramEpoch[c] = cellEpoch[c] /\ codeScrubbed[c] = TRUE))
        /\ (dmaEnabled[c] => cellState[c] = "Running")
        /\ (leaseActive[c] <=> corePhase[c] \in {"InGuestStep", "ExitedPendingCommit"})
        /\ (leaseActive[c] => coreLeaseEpoch[c] <= cellEpoch[c])

\* Monotonic Control-Plane Command Nonce Ordering
MonotonicControlNonceInvariant ==
    /\ lastNonce >= prevNonce
    /\ (lastNonce > 0 => lastNonce > prevNonce)

\* Temporal Liveness: Every restarting or faulted cell eventually returns to Running!
NonRunningCellsEventuallyRecover ==
    \A c \in Cells : [](cellState[c] \in {"Faulted", "Restarting"} => <>(cellState[c] = "Running"))

Spec ==
    /\ Init
    /\ [][Next]_vars
    /\ Fairness

===========================================================================
