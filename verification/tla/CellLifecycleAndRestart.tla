---------------------- MODULE CellLifecycleAndRestart ----------------------
\* Traceability to SPARK/Ada Implementation:
\*   - BootInitial            <-> NakedHyper_Lifecycle.Boot_Configured_Cell
\*   - CellWriteArena         <-> Guest execution + Mark_Cell_Arena_Initialized
\*   - TrapCellFault          <-> NakedHyper_Lifecycle.Trap_Cell_Fault
\*   - BeginRestart           <-> NakedHyper_Lifecycle.Begin_Cell_Restart
\*   - ScrubFramesCold        <-> HW_Scrub_And_Load_Cell_Payload (Preserve_Arena=False) + Mark_Cell_Frames_Scrubbed
\*   - ScrubCodePreserveArena <-> HW_Scrub_And_Load_Cell_Payload (Preserve_Arena=True)  + Mark_Cell_Frames_Scrubbed
\*   - FailedUpgradeAttempt   <-> Authorize_Signed_Control_Frame / Finalize_Verified_Hardware_Reload failure path
\*   - CompleteReloadBoot     <-> NakedHyper_Lifecycle.Complete_Cell_Reload_And_Boot
EXTENDS Naturals

CONSTANTS
    Cells,
    MaxEpoch,
    MaxSeq

States == {"Stopped", "Running", "Faulted", "Restarting"}

VARIABLES
    cellState,      \* [Cells -> States]
    cellEpoch,      \* [Cells -> 0..MaxEpoch]
    installedSeq,   \* [Cells -> 0..MaxSeq]
    prevSeq,        \* [Cells -> 0..MaxSeq]
    dmaActive,      \* [Cells -> BOOLEAN]
    codeScrubbed,   \* [Cells -> BOOLEAN]
    arenaValid,     \* [Cells -> BOOLEAN]
    arenaValue      \* [Cells -> 0..2] (0 = zeroized, 1..2 = authorized live arena state)

vars == <<cellState, cellEpoch, installedSeq, prevSeq, dmaActive,
          codeScrubbed, arenaValid, arenaValue>>

Init ==
    /\ cellState    = [c \in Cells |-> "Stopped"]
    /\ cellEpoch    = [c \in Cells |-> 0]
    /\ installedSeq = [c \in Cells |-> 0]
    /\ prevSeq      = [c \in Cells |-> 0]
    /\ dmaActive    = [c \in Cells |-> FALSE]
    /\ codeScrubbed = [c \in Cells |-> TRUE]
    /\ arenaValid   = [c \in Cells |-> FALSE]
    /\ arenaValue   = [c \in Cells |-> 0]

BootInitial(c, seq) ==
    /\ cellState[c] = "Stopped"
    /\ codeScrubbed[c] = TRUE
    /\ dmaActive[c] = FALSE
    /\ seq > installedSeq[c]
    /\ cellEpoch[c] < MaxEpoch
    /\ cellState'    = [cellState    EXCEPT ![c] = "Running"]
    /\ cellEpoch'    = [cellEpoch    EXCEPT ![c] = @ + 1]
    /\ prevSeq'      = [prevSeq      EXCEPT ![c] = installedSeq[c]]
    /\ installedSeq' = [installedSeq EXCEPT ![c] = seq]
    /\ dmaActive'    = [dmaActive    EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<codeScrubbed, arenaValid, arenaValue>>

CellWriteArena(c, val) ==
    /\ cellState[c] = "Running"
    /\ val \in {1, 2}
    /\ arenaValid' = [arenaValid EXCEPT ![c] = TRUE]
    /\ arenaValue' = [arenaValue EXCEPT ![c] = val]
    /\ UNCHANGED <<cellState, cellEpoch, installedSeq, prevSeq, dmaActive, codeScrubbed>>

TrapCellFault(c) ==
    /\ cellState[c] = "Running"
    /\ cellEpoch[c] < MaxEpoch
    /\ installedSeq[c] < MaxSeq
    /\ cellState'    = [cellState    EXCEPT ![c] = "Faulted"]
    /\ dmaActive'    = [dmaActive    EXCEPT ![c] = FALSE]
    /\ codeScrubbed' = [codeScrubbed EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<cellEpoch, installedSeq, prevSeq, arenaValid, arenaValue>>

BeginRestart(c) ==
    /\ cellState[c] \in {"Running", "Faulted"}
    /\ cellEpoch[c] < MaxEpoch
    /\ installedSeq[c] < MaxSeq
    /\ cellState'    = [cellState    EXCEPT ![c] = "Restarting"]
    /\ dmaActive'    = [dmaActive    EXCEPT ![c] = FALSE]
    /\ codeScrubbed' = [codeScrubbed EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<cellEpoch, installedSeq, prevSeq, arenaValid, arenaValue>>

ScrubFramesCold(c) ==
    /\ cellState[c] = "Restarting"
    /\ codeScrubbed[c] = FALSE
    /\ dmaActive[c] = FALSE
    /\ codeScrubbed' = [codeScrubbed EXCEPT ![c] = TRUE]
    /\ arenaValid'   = [arenaValid   EXCEPT ![c] = FALSE]
    /\ arenaValue'   = [arenaValue   EXCEPT ![c] = 0]
    /\ UNCHANGED <<cellState, cellEpoch, installedSeq, prevSeq, dmaActive>>

ScrubCodePreserveArena(c) ==
    /\ cellState[c] = "Restarting"
    /\ codeScrubbed[c] = FALSE
    /\ dmaActive[c] = FALSE
    /\ codeScrubbed' = [codeScrubbed EXCEPT ![c] = TRUE]
    \* If arena was never initialized, full Data_Frame is scrubbed (zero unauthorized data!)
    /\ arenaValue'   = [arenaValue   EXCEPT ![c] = IF arenaValid[c] THEN @ ELSE 0]
    /\ UNCHANGED <<cellState, cellEpoch, installedSeq, prevSeq, dmaActive, arenaValid>>

\* Failed live upgrade (bad manifest, rollback seq, bad Entry_PA, or post-load SHA mismatch):
\* Must fail closed leaving cell quarantined in "Restarting" with DMA off and codeScrubbed=FALSE!
FailedUpgradeAttempt(c) ==
    /\ cellState[c] = "Restarting"
    /\ dmaActive[c] = FALSE
    /\ codeScrubbed' = [codeScrubbed EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<cellState, cellEpoch, installedSeq, prevSeq, dmaActive, arenaValid, arenaValue>>

CompleteReloadBoot(c, newSeq) ==
    /\ cellState[c] = "Restarting"
    /\ codeScrubbed[c] = TRUE
    /\ dmaActive[c] = FALSE
    /\ cellEpoch[c] < MaxEpoch
    /\ newSeq > installedSeq[c] \* Strictly monotonic anti-rollback enforced by Lifecycle & Crypto
    /\ cellState'    = [cellState    EXCEPT ![c] = "Running"]
    /\ cellEpoch'    = [cellEpoch    EXCEPT ![c] = @ + 1]
    /\ prevSeq'      = [prevSeq      EXCEPT ![c] = installedSeq[c]]
    /\ installedSeq' = [installedSeq EXCEPT ![c] = newSeq]
    /\ dmaActive'    = [dmaActive    EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<codeScrubbed, arenaValid, arenaValue>>

Fairness ==
    /\ \A c \in Cells : WF_vars(cellState[c] = "Faulted" /\ BeginRestart(c))
    /\ \A c \in Cells : WF_vars(cellState[c] = "Restarting" /\ ~codeScrubbed[c]
                                /\ ScrubCodePreserveArena(c))
    /\ \A c \in Cells : SF_vars(cellState[c] = "Restarting" /\ codeScrubbed[c]
                                /\ installedSeq[c] < MaxSeq
                                /\ CompleteReloadBoot(c, installedSeq[c] + 1))

Next ==
    \/ \E c \in Cells, s \in 1..MaxSeq : BootInitial(c, s)
    \/ \E c \in Cells, v \in {1, 2} : CellWriteArena(c, v)
    \/ \E c \in Cells : TrapCellFault(c)
    \/ \E c \in Cells : BeginRestart(c)
    \/ \E c \in Cells : ScrubFramesCold(c)
    \/ \E c \in Cells : ScrubCodePreserveArena(c)
    \/ \E c \in Cells : FailedUpgradeAttempt(c)
    \/ \E c \in Cells, s \in 1..MaxSeq : CompleteReloadBoot(c, s)

TypeOK ==
    /\ cellState    \in [Cells -> States]
    /\ cellEpoch    \in [Cells -> 0..MaxEpoch]
    /\ installedSeq \in [Cells -> 0..MaxSeq]
    /\ prevSeq      \in [Cells -> 0..MaxSeq]
    /\ dmaActive    \in [Cells -> BOOLEAN]
    /\ codeScrubbed \in [Cells -> BOOLEAN]
    /\ arenaValid   \in [Cells -> BOOLEAN]
    /\ arenaValue   \in [Cells -> 0..2]

NoActiveDMAUnlessRunningInvariant ==
    \A c \in Cells :
        (cellState[c] \in {"Stopped", "Faulted", "Restarting"}) => (dmaActive[c] = FALSE)

RunningRequiresScrubbedCodeInvariant ==
    \A c \in Cells :
        (cellState[c] = "Running") => (codeScrubbed[c] = TRUE /\ cellEpoch[c] >= 1)

AntiRollbackMonotonicSeqInvariant ==
    \A c \in Cells :
        /\ installedSeq[c] >= prevSeq[c]
        /\ (cellState[c] = "Running" => installedSeq[c] > prevSeq[c])

AuthorizedArenaOnlyInvariant ==
    \A c \in Cells :
        (~arenaValid[c]) => (arenaValue[c] = 0)

FaultedCellsEventuallyRecover ==
    \A c \in Cells : [](cellState[c] = "Faulted" => <>(cellState[c] = "Running"))

Spec ==
    /\ Init
    /\ [][Next]_vars
    /\ Fairness

===========================================================================
