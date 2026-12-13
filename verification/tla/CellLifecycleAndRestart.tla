---------------------- MODULE CellLifecycleAndRestart ----------------------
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
    arenaValue      \* [Cells -> 0..2] (0 = empty, 1..2 = live in-memory customer data)

vars == <<cellState, cellEpoch, installedSeq, prevSeq, dmaActive, codeScrubbed, arenaValue>>

Init ==
    /\ cellState    = [c \in Cells |-> "Stopped"]
    /\ cellEpoch    = [c \in Cells |-> 0]
    /\ installedSeq = [c \in Cells |-> 0]
    /\ prevSeq      = [c \in Cells |-> 0]
    /\ dmaActive    = [c \in Cells |-> FALSE]
    /\ codeScrubbed = [c \in Cells |-> TRUE]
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
    /\ UNCHANGED <<codeScrubbed, arenaValue>>

CellWriteArena(c, val) ==
    /\ cellState[c] = "Running"
    /\ val \in {1, 2}
    /\ arenaValue' = [arenaValue EXCEPT ![c] = val]
    /\ UNCHANGED <<cellState, cellEpoch, installedSeq, prevSeq, dmaActive, codeScrubbed>>

TrapCellFault(c) ==
    /\ cellState[c] = "Running"
    /\ cellEpoch[c] < MaxEpoch
    /\ cellState'    = [cellState    EXCEPT ![c] = "Faulted"]
    /\ dmaActive'    = [dmaActive    EXCEPT ![c] = FALSE]
    /\ codeScrubbed' = [codeScrubbed EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<cellEpoch, installedSeq, prevSeq, arenaValue>>

BeginRestart(c) ==
    /\ cellState[c] \in {"Running", "Faulted"}
    /\ cellEpoch[c] < MaxEpoch
    /\ cellState'    = [cellState    EXCEPT ![c] = "Restarting"]
    /\ dmaActive'    = [dmaActive    EXCEPT ![c] = FALSE]
    /\ codeScrubbed' = [codeScrubbed EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<cellEpoch, installedSeq, prevSeq, arenaValue>>

ScrubFramesCold(c) ==
    /\ cellState[c] = "Restarting"
    /\ codeScrubbed[c] = FALSE
    /\ dmaActive[c] = FALSE
    /\ codeScrubbed' = [codeScrubbed EXCEPT ![c] = TRUE]
    /\ arenaValue'   = [arenaValue   EXCEPT ![c] = 0]
    /\ UNCHANGED <<cellState, cellEpoch, installedSeq, prevSeq, dmaActive>>

ScrubCodePreserveArena(c) ==
    /\ cellState[c] = "Restarting"
    /\ codeScrubbed[c] = FALSE
    /\ dmaActive[c] = FALSE
    /\ codeScrubbed' = [codeScrubbed EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<cellState, cellEpoch, installedSeq, prevSeq, dmaActive, arenaValue>>

CompleteReloadBoot(c, newSeq) ==
    /\ cellState[c] = "Restarting"
    /\ codeScrubbed[c] = TRUE
    /\ dmaActive[c] = FALSE
    /\ cellEpoch[c] < MaxEpoch
    /\ newSeq >= installedSeq[c] \* Same version on crash-reboot, strictly > on upgrade
    /\ cellState'    = [cellState    EXCEPT ![c] = "Running"]
    /\ cellEpoch'    = [cellEpoch    EXCEPT ![c] = @ + 1]
    /\ prevSeq'      = [prevSeq      EXCEPT ![c] = installedSeq[c]]
    /\ installedSeq' = [installedSeq EXCEPT ![c] = newSeq]
    /\ dmaActive'    = [dmaActive    EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<codeScrubbed, arenaValue>>

RecoveryStep(c) ==
    \/ (cellState[c] = "Faulted" /\ BeginRestart(c))
    \/ (cellState[c] = "Restarting" /\ ~codeScrubbed[c] /\ ScrubCodePreserveArena(c))
    \/ (cellState[c] = "Restarting" /\ codeScrubbed[c] /\ CompleteReloadBoot(c, installedSeq[c]))

Next ==
    \/ \E c \in Cells, s \in 1..MaxSeq : BootInitial(c, s)
    \/ \E c \in Cells, v \in {1, 2} : CellWriteArena(c, v)
    \/ \E c \in Cells : TrapCellFault(c)
    \/ \E c \in Cells : BeginRestart(c)
    \/ \E c \in Cells : ScrubFramesCold(c)
    \/ \E c \in Cells : ScrubCodePreserveArena(c)
    \/ \E c \in Cells, s \in 1..MaxSeq : CompleteReloadBoot(c, s)

TypeOK ==
    /\ cellState    \in [Cells -> States]
    /\ cellEpoch    \in [Cells -> 0..MaxEpoch]
    /\ installedSeq \in [Cells -> 0..MaxSeq]
    /\ prevSeq      \in [Cells -> 0..MaxSeq]
    /\ dmaActive    \in [Cells -> BOOLEAN]
    /\ codeScrubbed \in [Cells -> BOOLEAN]
    /\ arenaValue   \in [Cells -> 0..2]

NoActiveDMAUnlessRunningInvariant ==
    \A c \in Cells :
        (cellState[c] \in {"Stopped", "Faulted", "Restarting"}) => (dmaActive[c] = FALSE)

RunningRequiresScrubbedCodeInvariant ==
    \A c \in Cells :
        (cellState[c] = "Running") => (codeScrubbed[c] = TRUE /\ cellEpoch[c] >= 1)

AntiRollbackMonotonicSeqInvariant ==
    \A c \in Cells : installedSeq[c] >= prevSeq[c]

FaultedCellsEventuallyRecover ==
    \A c \in Cells : [](cellState[c] = "Faulted" => <>(cellState[c] = "Running"))

Spec ==
    /\ Init
    /\ [][Next]_vars
    /\ \A c \in Cells : WF_vars(RecoveryStep(c))

===========================================================================
