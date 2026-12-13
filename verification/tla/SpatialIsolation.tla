------------------------- MODULE SpatialIsolation -------------------------
\* Traceability to SPARK/Ada Implementation:
\*   - AllocateFrame      <-> NakedHyper_Partitions.Allocate_Cell_Frame + NakedHyper_S2MMU.Build_Cell_S2_Table
\*   - ReleaseCellFrames  <-> NakedHyper_Partitions.Release_Cell_Frames + NakedHyper_IOMMU.Quiesce_Cell_Devices
\*   - InstallCellS2Table <-> NakedHyper_HW.HW_Install_Cell_S2_Table + NakedHyper_Arch_Spec.Build_{ARM64_S2,X86_NPT}_Hierarchy
\*   - PublishBootReady   <-> NakedHyper_HW.HW_Publish_Boot_Ready (stlr / mfence release barrier)
\*   - AssignDevice       <-> NakedHyper_IOMMU.Assign_Device + Enable_Cell_Devices
\*   - QuiesceCellDMA     <-> NakedHyper_IOMMU.Quiesce_Cell_Devices
\*   - ReleaseCellDevices <-> NakedHyper_IOMMU.Release_Cell_Devices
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
    s2Mapped,       \* [Cells -> [AllFrames -> Perms]] (SPARK-built Stage-2/NPT table)
    hwS2Installed,  \* [Cells -> BOOLEAN] (Hardware VTTBR_EL2 / N_CR3 installed)
    hwInstalledMap, \* [Cells -> [AllFrames -> Perms]] (Table active in MMU hardware)
    hwVMID,         \* [Cells -> Cells \cup {0}] (Hardware TLB VMID / ASID tag)
    bootPublished,  \* BOOLEAN (Core 0 release-published boot readiness to AP cores)
    devOwner,       \* [Devices -> Cells \cup {0}]
    devDMAEnabled   \* [Devices -> BOOLEAN]

vars == <<frameOwner, frameKind, framePerm, s2Mapped, hwS2Installed,
          hwInstalledMap, hwVMID, bootPublished, devOwner, devDMAEnabled>>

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
    /\ frameOwner     = [f \in AllFrames |-> 0]
    /\ frameKind      = [f \in AllFrames |-> IF f \in HypFrames THEN "Hyp" ELSE "Free"]
    /\ framePerm      = [f \in AllFrames |-> IF f \in HypFrames THEN "RW" ELSE "None"]
    /\ s2Mapped       = [c \in Cells |-> [f \in AllFrames |-> "None"]]
    /\ hwS2Installed  = [c \in Cells |-> FALSE]
    /\ hwInstalledMap = [c \in Cells |-> [f \in AllFrames |-> "None"]]
    /\ hwVMID         = [c \in Cells |-> 0]
    /\ bootPublished  = FALSE
    /\ devOwner       = [d \in Devices |-> 0]
    /\ devDMAEnabled  = [d \in Devices |-> FALSE]

AllocateFrame(c, f, p) ==
    /\ ~bootPublished \* Static partition frames allocated prior to boot publication
    /\ f \in GuestFrames
    /\ p \in {"RO", "RW", "RX"}
    /\ frameKind[f] = "Free"
    /\ frameOwner' = [frameOwner EXCEPT ![f] = c]
    /\ frameKind'  = [frameKind  EXCEPT ![f] = "Cell"]
    /\ framePerm'  = [framePerm  EXCEPT ![f] = p]
    /\ s2Mapped'   = RebuildS2(frameOwner', frameKind', framePerm')
    /\ hwInstalledMap' = [hwInstalledMap EXCEPT ![c] =
                            IF hwS2Installed[c] THEN s2Mapped'[c] ELSE @]
    /\ UNCHANGED <<hwS2Installed, hwVMID, bootPublished, devOwner, devDMAEnabled>>

InstallCellS2Table(c) ==
    /\ \A f \in HypFrames : s2Mapped[c][f] = "None"
    /\ hwS2Installed'  = [hwS2Installed  EXCEPT ![c] = TRUE]
    /\ hwInstalledMap' = [hwInstalledMap EXCEPT ![c] = s2Mapped[c]]
    /\ hwVMID'         = [hwVMID         EXCEPT ![c] = c]
    /\ UNCHANGED <<frameOwner, frameKind, framePerm, s2Mapped, bootPublished, devOwner, devDMAEnabled>>

PublishBootReady ==
    /\ ~bootPublished
    /\ \A c \in Cells : hwS2Installed[c] = TRUE
    /\ bootPublished' = TRUE
    /\ UNCHANGED <<frameOwner, frameKind, framePerm, s2Mapped, hwS2Installed,
                   hwInstalledMap, hwVMID, devOwner, devDMAEnabled>>

ReleaseCellFrames(c) ==
    /\ ~bootPublished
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
    /\ hwInstalledMap' = [hwInstalledMap EXCEPT ![c] =
                            IF hwS2Installed[c] THEN s2Mapped'[c] ELSE @]
    /\ devDMAEnabled' = [d \in Devices |->
                           IF devOwner[d] = c THEN FALSE ELSE devDMAEnabled[d]]
    /\ UNCHANGED <<hwS2Installed, hwVMID, bootPublished, devOwner>>

AssignDevice(d, c) ==
    /\ devOwner[d] = 0
    /\ devOwner' = [devOwner EXCEPT ![d] = c]
    /\ devDMAEnabled' = [devDMAEnabled EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<frameOwner, frameKind, framePerm, s2Mapped, hwS2Installed,
                   hwInstalledMap, hwVMID, bootPublished>>

QuiesceCellDMA(c) ==
    /\ devDMAEnabled' = [d \in Devices |->
                           IF devOwner[d] = c THEN FALSE ELSE devDMAEnabled[d]]
    /\ UNCHANGED <<frameOwner, frameKind, framePerm, s2Mapped, hwS2Installed,
                   hwInstalledMap, hwVMID, bootPublished, devOwner>>

ReleaseCellDevices(c) ==
    /\ devOwner' = [d \in Devices |-> IF devOwner[d] = c THEN 0 ELSE devOwner[d]]
    /\ devDMAEnabled' = [d \in Devices |-> IF devOwner[d] = c THEN FALSE ELSE devDMAEnabled[d]]
    /\ UNCHANGED <<frameOwner, frameKind, framePerm, s2Mapped, hwS2Installed,
                   hwInstalledMap, hwVMID, bootPublished>>

Next ==
    \/ \E c \in Cells, f \in GuestFrames, p \in {"RO", "RW", "RX"} : AllocateFrame(c, f, p)
    \/ \E c \in Cells : InstallCellS2Table(c)
    \/ PublishBootReady
    \/ \E c \in Cells : ReleaseCellFrames(c)
    \/ \E d \in Devices, c \in Cells : AssignDevice(d, c)
    \/ \E c \in Cells : QuiesceCellDMA(c)
    \/ \E c \in Cells : ReleaseCellDevices(c)

TypeOK ==
    /\ frameOwner     \in [AllFrames -> Cells \cup {0}]
    /\ frameKind      \in [AllFrames -> {"Hyp", "Free", "Cell"}]
    /\ framePerm      \in [AllFrames -> Perms]
    /\ s2Mapped       \in [Cells -> [AllFrames -> Perms]]
    /\ hwS2Installed  \in [Cells -> BOOLEAN]
    /\ hwInstalledMap \in [Cells -> [AllFrames -> Perms]]
    /\ hwVMID         \in [Cells -> Cells \cup {0}]
    /\ bootPublished  \in BOOLEAN
    /\ devOwner       \in [Devices -> Cells \cup {0}]
    /\ devDMAEnabled  \in [Devices -> BOOLEAN]

HypervisorSelfProtectionInvariant ==
    \A f \in HypFrames :
        /\ frameKind[f] = "Hyp"
        /\ frameOwner[f] = 0
        /\ \A c \in Cells :
            /\ s2Mapped[c][f] = "None"
            /\ hwInstalledMap[c][f] = "None"

DisjointCellMemoryInvariant ==
    \A c1, c2 \in Cells :
        (c1 /= c2) =>
            \A f \in AllFrames :
                /\ ~(s2Mapped[c1][f] /= "None" /\ s2Mapped[c2][f] /= "None")
                /\ ~(hwInstalledMap[c1][f] /= "None" /\ hwInstalledMap[c2][f] /= "None")

StrictWXHardwareInvariant ==
    \A c \in Cells, f \in AllFrames :
        /\ s2Mapped[c][f] \in {"None", "RO", "RW", "RX"}
        /\ hwInstalledMap[c][f] \in {"None", "RO", "RW", "RX"}

HardwareInstallationConsistencyInvariant ==
    /\ (bootPublished =>
          \A c \in Cells :
              /\ hwS2Installed[c] = TRUE
              /\ hwInstalledMap[c] = s2Mapped[c]
              /\ hwVMID[c] = c)
    /\ \A c1, c2 \in Cells :
          (c1 /= c2 /\ hwS2Installed[c1] /\ hwS2Installed[c2]) =>
              (hwVMID[c1] /= hwVMID[c2])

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
