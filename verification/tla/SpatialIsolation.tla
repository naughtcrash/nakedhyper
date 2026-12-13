------------------------- MODULE SpatialIsolation -------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS
    Cells,
    HypFrames,
    GuestFrames,
    Devices

AllFrames == HypFrames \cup GuestFrames
Perms == {"None", "RO", "RW", "RX"}

VARIABLES
    frameOwner,     \* [AllFrames -> Cells \cup {0}] (0 = Hypervisor or Free)
    frameKind,      \* [AllFrames -> {"Hyp", "Free", "Cell"}]
    framePerm,      \* [AllFrames -> Perms]
    s2Mapped,       \* [Cells -> [AllFrames -> Perms]]
    devOwner,       \* [Devices -> Cells \cup {0}]
    devDMAEnabled   \* [Devices -> BOOLEAN]

vars == <<frameOwner, frameKind, framePerm, s2Mapped, devOwner, devDMAEnabled>>

RebuildS2(ownerMap, kindMap, permMap) ==
    [c \in Cells |->
        [f \in AllFrames |->
            IF kindMap[f] = "Cell" /\ ownerMap[f] = c THEN permMap[f]
            ELSE "None"]]

AuthorizeDMA(d, f, isWrite) ==
    /\ devOwner[d] \in Cells
    /\ devDMAEnabled[d] = TRUE
    /\ frameKind[f] = "Cell"
    /\ frameOwner[f] = devOwner[d]
    /\ (isWrite => framePerm[f] = "RW")

Init ==
    /\ frameOwner    = [f \in AllFrames |-> 0]
    /\ frameKind     = [f \in AllFrames |-> IF f \in HypFrames THEN "Hyp" ELSE "Free"]
    /\ framePerm     = [f \in AllFrames |-> IF f \in HypFrames THEN "RW" ELSE "None"]
    /\ s2Mapped      = [c \in Cells |-> [f \in AllFrames |-> "None"]]
    /\ devOwner      = [d \in Devices |-> 0]
    /\ devDMAEnabled = [d \in Devices |-> FALSE]

AllocateFrame(c, f, p) ==
    /\ f \in GuestFrames
    /\ p \in {"RO", "RW", "RX"}
    /\ frameKind[f] = "Free"
    /\ frameOwner' = [frameOwner EXCEPT ![f] = c]
    /\ frameKind'  = [frameKind  EXCEPT ![f] = "Cell"]
    /\ framePerm'  = [framePerm  EXCEPT ![f] = p]
    /\ s2Mapped'   = RebuildS2(frameOwner', frameKind', framePerm')
    /\ UNCHANGED <<devOwner, devDMAEnabled>>

ReleaseCellFrames(c) ==
    /\ frameOwner' = [f \in AllFrames |->
                        IF frameKind[f] = "Cell" /\ frameOwner[f] = c THEN 0
                        ELSE frameOwner[f]]
    /\ frameKind'  = [f \in AllFrames |->
                        IF frameKind[f] = "Cell" /\ frameOwner[f] = c THEN "Free"
                        ELSE frameKind[f]]
    /\ framePerm'  = [f \in AllFrames |->
                        IF frameKind[f] = "Cell" /\ frameOwner[f] = c THEN "None"
                        ELSE framePerm[f]]
    /\ s2Mapped'   = RebuildS2(frameOwner', frameKind', framePerm')
    /\ devDMAEnabled' = [d \in Devices |->
                           IF devOwner[d] = c THEN FALSE ELSE devDMAEnabled[d]]
    /\ UNCHANGED <<devOwner>>

AssignDevice(d, c) ==
    /\ devOwner[d] = 0
    /\ devOwner' = [devOwner EXCEPT ![d] = c]
    /\ devDMAEnabled' = [devDMAEnabled EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<frameOwner, frameKind, framePerm, s2Mapped>>

QuiesceCellDMA(c) ==
    /\ devDMAEnabled' = [d \in Devices |->
                           IF devOwner[d] = c THEN FALSE ELSE devDMAEnabled[d]]
    /\ UNCHANGED <<frameOwner, frameKind, framePerm, s2Mapped, devOwner>>

ReleaseCellDevices(c) ==
    /\ devOwner' = [d \in Devices |-> IF devOwner[d] = c THEN 0 ELSE devOwner[d]]
    /\ devDMAEnabled' = [d \in Devices |-> IF devOwner[d] = c THEN FALSE ELSE devDMAEnabled[d]]
    /\ UNCHANGED <<frameOwner, frameKind, framePerm, s2Mapped>>

Next ==
    \/ \E c \in Cells, f \in GuestFrames, p \in {"RO", "RW", "RX"} : AllocateFrame(c, f, p)
    \/ \E c \in Cells : ReleaseCellFrames(c)
    \/ \E d \in Devices, c \in Cells : AssignDevice(d, c)
    \/ \E c \in Cells : QuiesceCellDMA(c)
    \/ \E c \in Cells : ReleaseCellDevices(c)

TypeOK ==
    /\ frameOwner    \in [AllFrames -> Cells \cup {0}]
    /\ frameKind     \in [AllFrames -> {"Hyp", "Free", "Cell"}]
    /\ framePerm     \in [AllFrames -> Perms]
    /\ s2Mapped      \in [Cells -> [AllFrames -> Perms]]
    /\ devOwner      \in [Devices -> Cells \cup {0}]
    /\ devDMAEnabled \in [Devices -> BOOLEAN]

HypervisorSelfProtectionInvariant ==
    \A f \in HypFrames :
        /\ frameKind[f] = "Hyp"
        /\ frameOwner[f] = 0
        /\ \A c \in Cells : s2Mapped[c][f] = "None"

DisjointCellMemoryInvariant ==
    \A c1, c2 \in Cells :
        (c1 /= c2) =>
            \A f \in AllFrames :
                ~(s2Mapped[c1][f] /= "None" /\ s2Mapped[c2][f] /= "None")

StrictWXHardwareInvariant ==
    \A c \in Cells, f \in AllFrames :
        s2Mapped[c][f] \in {"None", "RO", "RW", "RX"}

IOMMUDMABoundsInvariant ==
    \A d \in Devices, f \in AllFrames, w \in BOOLEAN :
        AuthorizeDMA(d, f, w) =>
            /\ f \notin HypFrames
            /\ devOwner[d] \in Cells
            /\ s2Mapped[devOwner[d]][f] /= "None"
            /\ (w => s2Mapped[devOwner[d]][f] = "RW")
            /\ \A other \in Cells : (other /= devOwner[d]) => s2Mapped[other][f] = "None"

Spec == Init /\ [][Next]_vars

===========================================================================
