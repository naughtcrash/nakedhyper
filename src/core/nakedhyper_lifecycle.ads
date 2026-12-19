pragma SPARK_Mode (On);

with Interfaces;            use Interfaces;
with NakedHyper_Types;      use NakedHyper_Types;
with NakedHyper_Partitions; use NakedHyper_Partitions;
with NakedHyper_IOMMU;      use NakedHyper_IOMMU;
with NakedHyper_Bus;        use NakedHyper_Bus;

package NakedHyper_Lifecycle is

   type Cell_Record is record
      State          : Cell_State           := Cell_Unconfigured;
      CPU_Share      : Valid_Cell_CPU_Share := Max_CPU_Share_Units;
      Epoch          : Unsigned_64          := 0;
      Installed_Seq  : Unsigned_64          := 0;
      Entry_PA       : Unsigned_64          := 0;
      Fault_Count    : Unsigned_64          := 0;
      Last_Fault_Syn : Unsigned_64          := 0;
      Code_Scrubbed  : Boolean              := False;
      Arena_Valid    : Boolean              := False;
   end record;

   type Cell_Table is array (Cell_ID) of Cell_Record;

   type Hypervisor_State is record
      Partitions  : Partition_Table;
      IOMMU       : IOMMU_Table;
      Bus         : Bus_Table;
      Cells       : Cell_Table;
      Provider_PK : Bytes_32    := (others => 0);
      Last_Nonce  : Unsigned_64 := 0;
   end record;

   function Cell_Invariant
     (C    : Cell_ID;
      Rec  : Cell_Record;
      Part : Partition_Table;
      IO   : IOMMU_Table) return Boolean is
     ((if Rec.State = Cell_Unconfigured then
          not Cell_Has_Any_Core (Part, C)
          and then All_Cell_Devices_Quiesced (IO, C))
      and then
      (if Rec.State in Cell_Stopped | Cell_Faulted | Cell_Restarting then
          All_Cell_Devices_Quiesced (IO, C))
      and then
      (if Rec.State = Cell_Running then
          Rec.Epoch >= 1
          and then Cell_Has_Any_Core (Part, C)
          and then Cell_Has_Any_Code_Frame (Part, C)));

   function P_Frame_Is_RX_Code
     (P : Partition_Table;
      F : Allocatable_Frame_Index) return Boolean
   is
     (P.Frames (F).Perm = Perm_RX and then not P.Frames (F).Is_Arena);

   function P_Frame_Is_RW_Arena
     (P : Partition_Table;
      F : Allocatable_Frame_Index) return Boolean
   is
     (P.Frames (F).Perm = Perm_RW and then P.Frames (F).Is_Arena);

   function Hypervisor_Well_Formed (H : Hypervisor_State) return Boolean is
     (Partition_Well_Formed (H.Partitions)
      and then IOMMU_Well_Formed (H.IOMMU)
      and then Bus_Well_Formed (H.Bus)
      and then (for all C in Cell_ID =>
                   Cell_Invariant (C, H.Cells (C), H.Partitions, H.IOMMU)));

   procedure Init_Hypervisor
     (H           : out Hypervisor_State;
      Provider_PK : Bytes_32)
   with
     Global => null,
     Post   => Hypervisor_Well_Formed (H)
               and then H.Provider_PK = Provider_PK
               and then H.Last_Nonce = 0
               and then (for all Core in Core_ID => H.Partitions.Core_Owners (Core) = No_Cell)
               and then (for all Core in Core_ID =>
                            H.Partitions.Core_Modes (Core) = Core_Unassigned)
               and then (for all C in Cell_ID => H.Partitions.Cell_Cores (C) = No_Core)
               and then (for all F in Allocatable_Frame_Index =>
                           H.Partitions.Frames (F).Kind = Frame_Free)
               and then (for all Dev in Device_ID => not H.IOMMU.Devices (Dev).Assigned)
               and then (for all Ch in Channel_ID => not H.Bus.Channels (Ch).Configured)
               and then (for all C in Cell_ID =>
                           H.Cells (C).State = Cell_Unconfigured
                           and then H.Cells (C).Epoch = 0
                           and then H.Cells (C).Installed_Seq = 0);

   procedure Configure_Static_Cell
     (H          : in out Hypervisor_State;
      Cell       : Cell_ID;
      Core       : Guest_Core_ID;
      Code_Frame : Allocatable_Frame_Index;
      Data_Frame : Allocatable_Frame_Index;
      Entry_PA   : Unsigned_64;
      Status     : out Status_Code)
   with
     Global => null,
     Pre    => Hypervisor_Well_Formed (H) and then Code_Frame /= Data_Frame,
     Post   => Hypervisor_Well_Formed (H)
               and then H.Provider_PK = H'Old.Provider_PK
               and then H.Last_Nonce = H'Old.Last_Nonce
               and then H.IOMMU = H'Old.IOMMU
               and then H.Bus = H'Old.Bus
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then H.Cells (Other) = H'Old.Cells (Other)))
               and then (if Status = Status_OK then
                            H.Cells (Cell).State = Cell_Stopped
                            and then H.Cells (Cell).Epoch = H'Old.Cells (Cell).Epoch
                            and then H.Cells (Cell).Installed_Seq = H'Old.Cells (Cell).Installed_Seq
                            and then H.Cells (Cell).Code_Scrubbed
                            and then Cell_Owns_Core (H.Partitions, Cell, Core)
                            and then H.Partitions.Core_Modes (Core) = Core_Dedicated
                            and then H.Partitions.Cell_Cores (Cell) = Core
                            and then Cell_Owns_Frame (H.Partitions, Cell, Code_Frame)
                            and then P_Frame_Is_RX_Code (H.Partitions, Code_Frame)
                            and then Cell_Owns_Frame (H.Partitions, Cell, Data_Frame)
                            and then P_Frame_Is_RW_Arena (H.Partitions, Data_Frame)
                            and then (for all K in Core_ID =>
                                        (if K /= Core then
                                            H.Partitions.Core_Owners (K) =
                                              H'Old.Partitions.Core_Owners (K)
                                            and then H.Partitions.Core_Modes (K) =
                                                       H'Old.Partitions.Core_Modes (K)))
                            and then (for all Other in Cell_ID =>
                                        (if Other /= Cell then
                                            H.Partitions.Cell_Cores (Other) =
                                              H'Old.Partitions.Cell_Cores (Other)))
                            and then (for all F in Frame_Index =>
                                        (if F /= Code_Frame and then F /= Data_Frame then
                                            H.Partitions.Frames (F) =
                                              H'Old.Partitions.Frames (F)))
                        else
                            H = H'Old);

   procedure Configure_Fractional_Cell
     (H          : in out Hypervisor_State;
      Cell       : Cell_ID;
      Core       : Guest_Core_ID;
      CPU_Share  : Valid_Cell_CPU_Share;
      Code_Frame : Allocatable_Frame_Index;
      Data_Frame : Allocatable_Frame_Index;
      Entry_PA   : Unsigned_64;
      Status     : out Status_Code)
   with
     Global => null,
     Pre    => Hypervisor_Well_Formed (H) and then Code_Frame /= Data_Frame,
     Post   => Hypervisor_Well_Formed (H)
               and then H.Provider_PK = H'Old.Provider_PK
               and then H.Last_Nonce = H'Old.Last_Nonce
               and then H.IOMMU = H'Old.IOMMU
               and then H.Bus = H'Old.Bus
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then H.Cells (Other) = H'Old.Cells (Other)))
               and then (if Status = Status_OK then
                            H.Cells (Cell).State = Cell_Stopped
                            and then H.Cells (Cell).CPU_Share = CPU_Share
                            and then H.Cells (Cell).Epoch = H'Old.Cells (Cell).Epoch
                            and then H.Cells (Cell).Installed_Seq = H'Old.Cells (Cell).Installed_Seq
                            and then H.Cells (Cell).Code_Scrubbed
                            and then Cell_Shares_Core_Fractionally (H.Partitions, Cell, Core)
                            and then Cell_Authorized_On_Core (H.Partitions, Cell, Core)
                            and then H.Partitions.Core_Owners = H'Old.Partitions.Core_Owners
                            and then (for all K in Core_ID =>
                                        (if K /= Core then
                                            H.Partitions.Core_Modes (K) =
                                              H'Old.Partitions.Core_Modes (K)))
                            and then Cell_Owns_Frame (H.Partitions, Cell, Code_Frame)
                            and then P_Frame_Is_RX_Code (H.Partitions, Code_Frame)
                            and then Cell_Owns_Frame (H.Partitions, Cell, Data_Frame)
                            and then P_Frame_Is_RW_Arena (H.Partitions, Data_Frame)
                            and then (for all Other in Cell_ID =>
                                        (if Other /= Cell then
                                            H.Partitions.Cell_Cores (Other) =
                                              H'Old.Partitions.Cell_Cores (Other)))
                            and then (for all F in Frame_Index =>
                                        (if F /= Code_Frame and then F /= Data_Frame then
                                            H.Partitions.Frames (F) =
                                              H'Old.Partitions.Frames (F)))
                         else
                            H = H'Old);

   procedure Boot_Configured_Cell
     (H         : in out Hypervisor_State;
      Cell      : Cell_ID;
      Build_Seq : Unsigned_64;
      Status    : out Status_Code)
   with
     Global => null,
     Pre    => Hypervisor_Well_Formed (H)
               and then H.Cells (Cell).Epoch < Unsigned_64'Last,
     Post   => Hypervisor_Well_Formed (H)
               and then H.Provider_PK = H'Old.Provider_PK
               and then H.Last_Nonce = H'Old.Last_Nonce
               and then Status not in Status_Auth_Failed | Status_Replay_Detected
               and then H.Partitions = H'Old.Partitions
               and then H.Bus = H'Old.Bus
               and then H.Cells (Cell).Installed_Seq >= H'Old.Cells (Cell).Installed_Seq
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then H.Cells (Other) = H'Old.Cells (Other)))
               and then (if Status = Status_OK then
                            Build_Seq > H'Old.Cells (Cell).Installed_Seq
                            and then H.Cells (Cell).State = Cell_Running
                            and then H.Cells (Cell).Epoch = H'Old.Cells (Cell).Epoch + 1
                            and then H.Cells (Cell).Installed_Seq = Build_Seq
                         else
                            H = H'Old);

   --  Hardware Trap / Stage-2 Fault / Watchdog Containment:
   --  Atomically quarantines ONLY the faulting cell and quiesces ONLY its DMA.
   --  Proves every other running cell (Other /= Cell) continues uninterrupted!
   procedure Trap_Cell_Fault
     (H        : in out Hypervisor_State;
      Cell     : Cell_ID;
      Syndrome : Unsigned_64)
   with
     Global => null,
     Pre    => Hypervisor_Well_Formed (H)
               and then H.Cells (Cell).State = Cell_Running
               and then H.Cells (Cell).Fault_Count < Unsigned_64'Last,
     Post   => Hypervisor_Well_Formed (H)
               and then H.Provider_PK = H'Old.Provider_PK
               and then H.Last_Nonce = H'Old.Last_Nonce
               and then H.Partitions = H'Old.Partitions
               and then H.Bus = H'Old.Bus
               and then H.Cells (Cell).State = Cell_Faulted
               and then H.Cells (Cell).Epoch = H'Old.Cells (Cell).Epoch
               and then H.Cells (Cell).Fault_Count = H'Old.Cells (Cell).Fault_Count + 1
               and then All_Cell_Devices_Quiesced (H.IOMMU, Cell)
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then H.Cells (Other) = H'Old.Cells (Other)));

   --  Step 1 of Independent Cell Restart or Upgrade:
   --  Quiesces Cell's DMA, notifies Cell's NakedBus channels (bumping epochs),
   --  and marks Code_Scrubbed := False so Cell cannot re-enter Running until
   --  its physical memory frames have been zeroized & reloaded!
   procedure Begin_Cell_Restart
     (H      : in out Hypervisor_State;
      Cell   : Cell_ID;
      Status : out Status_Code)
   with
     Global => null,
     Pre    => Hypervisor_Well_Formed (H)
               and then (for all Ch in Channel_ID =>
                           H.Bus.Channels (Ch).Epoch < Unsigned_64'Last),
     Post   => Hypervisor_Well_Formed (H)
               and then H.Provider_PK = H'Old.Provider_PK
               and then H.Last_Nonce = H'Old.Last_Nonce
               and then Status not in Status_Auth_Failed | Status_Replay_Detected
               and then H.Partitions = H'Old.Partitions
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then H.Cells (Other) = H'Old.Cells (Other)))
               and then (if H'Old.Cells (Cell).State in Cell_Running | Cell_Faulted | Cell_Stopped then
                            Status = Status_OK
                            and then H.Cells (Cell).State = Cell_Restarting
                            and then H.Cells (Cell).Epoch = H'Old.Cells (Cell).Epoch
                            and then not H.Cells (Cell).Code_Scrubbed
                            and then All_Cell_Devices_Quiesced (H.IOMMU, Cell)
                         else
                            Status = Status_Invalid_State and then H = H'Old);

   procedure Mark_Cell_Frames_Scrubbed
     (H              : in out Hypervisor_State;
      Cell           : Cell_ID;
      Preserve_Arena : Boolean;
      Status         : out Status_Code)
   with
     Global => null,
     Pre    => Hypervisor_Well_Formed (H),
     Post   => Hypervisor_Well_Formed (H)
               and then H.Provider_PK = H'Old.Provider_PK
               and then H.Last_Nonce = H'Old.Last_Nonce
               and then Status not in Status_Auth_Failed | Status_Replay_Detected
               and then H.Partitions = H'Old.Partitions
               and then H.IOMMU = H'Old.IOMMU
               and then H.Bus = H'Old.Bus
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then H.Cells (Other) = H'Old.Cells (Other)))
               and then (if H'Old.Cells (Cell).State = Cell_Restarting then
                            Status = Status_OK
                            and then H.Cells (Cell).State = Cell_Restarting
                            and then H.Cells (Cell).Epoch = H'Old.Cells (Cell).Epoch
                            and then H.Cells (Cell).Installed_Seq = H'Old.Cells (Cell).Installed_Seq
                            and then H.Cells (Cell).Code_Scrubbed
                            and then H.Cells (Cell).Arena_Valid =
                                       (Preserve_Arena and then H'Old.Cells (Cell).Arena_Valid)
                         else
                            Status = Status_Invalid_State and then H = H'Old);

   --  Step 2 of Independent Cell Restart / Hitless Arena Warm-Upgrade:
   --  Requires Code_Scrubbed = True, All_Cell_Devices_Quiesced, and active core+frames.
   procedure Complete_Cell_Reload_And_Boot
     (H             : in out Hypervisor_State;
      Cell          : Cell_ID;
      New_Entry_PA  : Unsigned_64;
      New_Build_Seq : Unsigned_64;
      Status        : out Status_Code)
   with
     Global => null,
     Pre    => Hypervisor_Well_Formed (H)
               and then H.Cells (Cell).Epoch < Unsigned_64'Last,
     Post   => Hypervisor_Well_Formed (H)
               and then H.Provider_PK = H'Old.Provider_PK
               and then H.Last_Nonce = H'Old.Last_Nonce
               and then Status not in Status_Auth_Failed | Status_Replay_Detected
               and then H.Partitions = H'Old.Partitions
               and then H.Bus = H'Old.Bus
               and then H.Cells (Cell).Installed_Seq >= H'Old.Cells (Cell).Installed_Seq
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then H.Cells (Other) = H'Old.Cells (Other)))
               and then (if Status = Status_OK then
                            H'Old.Cells (Cell).State = Cell_Restarting
                            and then H'Old.Cells (Cell).Code_Scrubbed
                            and then New_Build_Seq > H'Old.Cells (Cell).Installed_Seq
                            and then H.Cells (Cell).State = Cell_Running
                            and then H.Cells (Cell).Epoch = H'Old.Cells (Cell).Epoch + 1
                            and then H.Cells (Cell).Installed_Seq = New_Build_Seq
                            and then H.Cells (Cell).Entry_PA = New_Entry_PA
                         else
                            H = H'Old);

   procedure Mark_Cell_Arena_Initialized
     (H    : in out Hypervisor_State;
      Cell : Cell_ID)
   with
     Global => null,
     Pre    => Hypervisor_Well_Formed (H) and then H.Cells (Cell).State = Cell_Running,
     Post   => Hypervisor_Well_Formed (H)
               and then H.Provider_PK = H'Old.Provider_PK
               and then H.Last_Nonce = H'Old.Last_Nonce
               and then H.Partitions = H'Old.Partitions
               and then H.IOMMU = H'Old.IOMMU
               and then H.Bus = H'Old.Bus
               and then H.Cells (Cell).State = H'Old.Cells (Cell).State
               and then H.Cells (Cell).Epoch = H'Old.Cells (Cell).Epoch
               and then H.Cells (Cell).Installed_Seq = H'Old.Cells (Cell).Installed_Seq
               and then H.Cells (Cell).Arena_Valid
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then H.Cells (Other) = H'Old.Cells (Other)));

end NakedHyper_Lifecycle;
