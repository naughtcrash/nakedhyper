pragma SPARK_Mode (On);

with NakedHyper_Types; use NakedHyper_Types;

package NakedHyper_Partitions is

   type Frame_Descriptor is record
      Kind     : Frame_Owner_Kind := Frame_Free;
      Owner    : Opt_Cell_ID      := No_Cell;
      Perm     : Mem_Perm         := Perm_None;
      Attr     : Mem_Attr         := Mem_Normal_WB;
      Is_Arena : Boolean          := False;
   end record;

   type Frame_Array is array (Frame_Index) of Frame_Descriptor;
   type Core_Owner_Array is array (Core_ID) of Opt_Cell_ID;
   type Core_Mode_Array is array (Core_ID) of Core_Exec_Mode;
   type Cell_Core_Affinity_Array is array (Cell_ID) of Opt_Core_ID;

   type Partition_Table is record
      Frames      : Frame_Array;
      Core_Owners : Core_Owner_Array         := (others => No_Cell);
      Core_Modes  : Core_Mode_Array          := (others => Core_Unassigned);
      Cell_Cores  : Cell_Core_Affinity_Array := (others => No_Core);
   end record;

   function Frame_Well_Formed (F : Frame_Index; D : Frame_Descriptor) return Boolean is
     ((if F in Hypervisor_Frame_Index then
          D.Kind = Frame_Hypervisor
          and then D.Owner = No_Cell
          and then D.Perm = Perm_RW
          and then D.Attr = Mem_Normal_WB
          and then not D.Is_Arena
       else
          D.Kind /= Frame_Hypervisor)
      and then
      (if D.Kind = Frame_Free then
          D.Owner = No_Cell
          and then D.Perm = Perm_None
          and then D.Attr = Mem_Normal_WB
          and then not D.Is_Arena)
      and then
      (if D.Kind = Frame_Cell then
          D.Owner in Cell_ID
          and then D.Perm /= Perm_None
          and then Is_WX_Compliant (D.Perm)
          and then (if D.Attr = Mem_Device_MMIO then D.Perm /= Perm_RX)
          and then (if D.Is_Arena then D.Perm = Perm_RW and then D.Attr = Mem_Normal_WB)));

   function Core_Partition_Well_Formed (P : Partition_Table) return Boolean is
     (P.Core_Owners (Hypervisor_BSP_Core) = No_Cell
      and then P.Core_Modes (Hypervisor_BSP_Core) = Core_Unassigned
      and then
      (for all K in Guest_Core_ID =>
         (if P.Core_Modes (K) = Core_Unassigned then
             P.Core_Owners (K) = No_Cell
          elsif P.Core_Modes (K) = Core_Dedicated then
             P.Core_Owners (K) in Cell_ID
             and then P.Cell_Cores (P.Core_Owners (K)) = K
          else
             P.Core_Owners (K) = No_Cell))
      and then
      (for all C in Cell_ID =>
         P.Cell_Cores (C) /= Hypervisor_BSP_Core
         and then
         (if P.Cell_Cores (C) in Guest_Core_ID then
             P.Core_Modes (P.Cell_Cores (C)) in Core_Dedicated | Core_Fractional
             and then
             (if P.Core_Modes (P.Cell_Cores (C)) = Core_Dedicated then
                 P.Core_Owners (P.Cell_Cores (C)) = C))
         and then
         (for all K in Guest_Core_ID =>
            (if P.Core_Owners (K) = C then
                P.Core_Modes (K) = Core_Dedicated
                and then P.Cell_Cores (C) = K))));

   function Partition_Well_Formed (P : Partition_Table) return Boolean is
     (Core_Partition_Well_Formed (P)
      and then (for all F in Frame_Index => Frame_Well_Formed (F, P.Frames (F))));

   function Cell_Owns_Frame (P : Partition_Table; C : Cell_ID; F : Frame_Index) return Boolean is
     (P.Frames (F).Kind = Frame_Cell and then P.Frames (F).Owner = C);

   --  Exclusive Dedicated Physical-Core Ownership (1-to-1 Pinning Mode)
   function Cell_Owns_Core (P : Partition_Table; C : Cell_ID; Core : Core_ID) return Boolean is
     (P.Core_Owners (Core) = C);

   --  Authorized Fractional Temporal-Sharing Core Membership
   function Cell_Shares_Core_Fractionally
     (P    : Partition_Table;
      C    : Cell_ID;
      Core : Core_ID) return Boolean
   is
     (Core in Guest_Core_ID
      and then P.Core_Modes (Core) = Core_Fractional
      and then P.Cell_Cores (C) = Core);

   --  Unified Execution Authorization (Dedicated Exclusive OR Authorized Fractional)
   function Cell_Authorized_On_Core
     (P    : Partition_Table;
      C    : Cell_ID;
      Core : Core_ID) return Boolean
   is
     (Core in Guest_Core_ID and then P.Cell_Cores (C) = Core);

   function Cell_Has_Any_Core (P : Partition_Table; C : Cell_ID) return Boolean is
     (P.Cell_Cores (C) in Guest_Core_ID);

   function Cell_Has_Any_Code_Frame (P : Partition_Table; C : Cell_ID) return Boolean is
     (for some F in Allocatable_Frame_Index =>
        Cell_Owns_Frame (P, C, F) and then not P.Frames (F).Is_Arena);

   procedure Init_Partitions (P : out Partition_Table)
   with
     Global => null,
     Post   => Partition_Well_Formed (P)
               and then (for all Core in Core_ID =>
                           P.Core_Owners (Core) = No_Cell
                           and then P.Core_Modes (Core) = Core_Unassigned)
               and then (for all C in Cell_ID => P.Cell_Cores (C) = No_Core)
               and then (for all F in Hypervisor_Frame_Index =>
                           P.Frames (F).Kind = Frame_Hypervisor and then P.Frames (F).Owner = No_Cell)
               and then (for all F in Allocatable_Frame_Index =>
                           P.Frames (F).Kind = Frame_Free and then P.Frames (F).Owner = No_Cell);

   --  Dedicated Mode: Exclusive 1-to-1 Physical Core Assignment
   procedure Assign_Core
     (P      : in out Partition_Table;
      Cell   : Cell_ID;
      Core   : Guest_Core_ID;
      Status : out Status_Code)
   with
     Global => null,
     Pre    => Partition_Well_Formed (P),
     Post   => Partition_Well_Formed (P)
               and then P.Frames = P'Old.Frames
               and then (if P'Old.Core_Modes (Core) = Core_Unassigned
                            and then P'Old.Cell_Cores (Cell) = No_Core
                         then
                            Status = Status_OK
                            and then P.Core_Modes (Core) = Core_Dedicated
                            and then P.Core_Owners (Core) = Cell
                            and then P.Cell_Cores (Cell) = Core
                            and then Cell_Owns_Core (P, Cell, Core)
                            and then Cell_Authorized_On_Core (P, Cell, Core)
                            and then (for all K in Core_ID =>
                                        (if K /= Core then
                                            P.Core_Owners (K) = P'Old.Core_Owners (K)
                                            and then P.Core_Modes (K) = P'Old.Core_Modes (K)))
                            and then (for all Other in Cell_ID =>
                                        (if Other /= Cell then
                                            P.Cell_Cores (Other) = P'Old.Cell_Cores (Other)))
                         else
                            Status = Status_Resource_Busy
                            and then P = P'Old);

   --  Fractional Mode Step 1: Transition an Unassigned Core to Fractional Mode
   procedure Configure_Fractional_Core
     (P      : in out Partition_Table;
      Core   : Guest_Core_ID;
      Status : out Status_Code)
   with
     Global => null,
     Pre    => Partition_Well_Formed (P),
     Post   => Partition_Well_Formed (P)
               and then P.Frames = P'Old.Frames
               and then P.Core_Owners = P'Old.Core_Owners
               and then P.Cell_Cores = P'Old.Cell_Cores
               and then (if P'Old.Core_Modes (Core) = Core_Unassigned then
                            Status = Status_OK
                            and then P.Core_Modes (Core) = Core_Fractional
                            and then (for all K in Core_ID =>
                                        (if K /= Core then P.Core_Modes (K) = P'Old.Core_Modes (K)))
                         elsif P'Old.Core_Modes (Core) = Core_Fractional then
                            Status = Status_OK
                            and then P = P'Old
                         else
                            Status = Status_Resource_Busy
                            and then P = P'Old);

   --  Fractional Mode Step 2: Authorize a Single-vCPU Cell on a Fractional Core
   procedure Assign_Fractional_Core
     (P      : in out Partition_Table;
      Cell   : Cell_ID;
      Core   : Guest_Core_ID;
      Status : out Status_Code)
   with
     Global => null,
     Pre    => Partition_Well_Formed (P),
     Post   => Partition_Well_Formed (P)
               and then P.Frames = P'Old.Frames
               and then P.Core_Owners = P'Old.Core_Owners
               and then (if P'Old.Core_Modes (Core) = Core_Dedicated
                            or else P'Old.Cell_Cores (Cell) /= No_Core
                         then
                            Status = Status_Resource_Busy
                            and then P = P'Old
                         else
                            Status = Status_OK
                            and then P.Core_Modes (Core) = Core_Fractional
                            and then P.Cell_Cores (Cell) = Core
                            and then Cell_Shares_Core_Fractionally (P, Cell, Core)
                            and then Cell_Authorized_On_Core (P, Cell, Core)
                            and then (for all K in Core_ID =>
                                        (if K /= Core then P.Core_Modes (K) = P'Old.Core_Modes (K)))
                            and then (for all Other in Cell_ID =>
                                        (if Other /= Cell then
                                            P.Cell_Cores (Other) = P'Old.Cell_Cores (Other))));

   procedure Release_Cell_Cores
     (P    : in out Partition_Table;
      Cell : Cell_ID)
   with
     Global => null,
     Pre    => Partition_Well_Formed (P),
     Post   => Partition_Well_Formed (P)
               and then P.Frames = P'Old.Frames
               and then P.Cell_Cores (Cell) = No_Core
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then
                               P.Cell_Cores (Other) = P'Old.Cell_Cores (Other)))
               and then (for all K in Core_ID =>
                           (if P'Old.Core_Owners (K) = Cell then
                               P.Core_Owners (K) = No_Cell
                               and then P.Core_Modes (K) = Core_Unassigned
                            else
                               P.Core_Owners (K) = P'Old.Core_Owners (K)
                               and then P.Core_Modes (K) = P'Old.Core_Modes (K)));

   procedure Allocate_Cell_Frame
     (P        : in out Partition_Table;
      Cell     : Cell_ID;
      Frame    : Allocatable_Frame_Index;
      Perm     : Mem_Perm;
      Attr     : Mem_Attr;
      Is_Arena : Boolean;
      Status   : out Status_Code)
   with
     Global => null,
     Pre    => Partition_Well_Formed (P),
     Post   => Partition_Well_Formed (P)
               and then P.Core_Owners = P'Old.Core_Owners
               and then P.Core_Modes = P'Old.Core_Modes
               and then P.Cell_Cores = P'Old.Cell_Cores
               and then (if Perm = Perm_None
                            or else (Attr = Mem_Device_MMIO and then Perm = Perm_RX)
                            or else (Is_Arena and then (Perm /= Perm_RW or else Attr /= Mem_Normal_WB))
                         then
                            Status = Status_Permission_Denied and then P = P'Old
                         elsif P'Old.Frames (Frame).Kind /= Frame_Free then
                            Status = Status_Resource_Busy and then P = P'Old
                         else
                            Status = Status_OK
                            and then Cell_Owns_Frame (P, Cell, Frame)
                            and then P.Frames (Frame).Perm = Perm
                            and then P.Frames (Frame).Attr = Attr
                            and then P.Frames (Frame).Is_Arena = Is_Arena
                            and then (for all F in Frame_Index =>
                                        (if F /= Frame then P.Frames (F) = P'Old.Frames (F))));

   procedure Release_Cell_Frames
     (P              : in out Partition_Table;
      Cell           : Cell_ID;
      Preserve_Arena : Boolean)
   with
     Global => null,
     Pre    => Partition_Well_Formed (P),
     Post   => Partition_Well_Formed (P)
               and then P.Core_Owners = P'Old.Core_Owners
               and then P.Core_Modes = P'Old.Core_Modes
               and then P.Cell_Cores = P'Old.Cell_Cores
               and then (for all F in Frame_Index =>
                           (if P'Old.Frames (F).Kind = Frame_Cell
                               and then P'Old.Frames (F).Owner = Cell
                               and then not (Preserve_Arena and then P'Old.Frames (F).Is_Arena)
                            then
                               P.Frames (F).Kind = Frame_Free
                               and then P.Frames (F).Owner = No_Cell
                               and then P.Frames (F).Perm = Perm_None
                            else
                               P.Frames (F) = P'Old.Frames (F)));

   --  ======================================================================
   --  Ghost Spatial Isolation, Core-Mode Separation & Affinity Theorems
   --  ======================================================================

   procedure Theorem_Disjoint_Cell_Memory
     (P      : Partition_Table;
      Cell_A : Cell_ID;
      Cell_B : Cell_ID;
      F      : Frame_Index)
   with
     Ghost,
     Global => null,
     Pre    => Partition_Well_Formed (P) and then Cell_A /= Cell_B,
     Post   => not (Cell_Owns_Frame (P, Cell_A, F) and then Cell_Owns_Frame (P, Cell_B, F));

   procedure Theorem_Hypervisor_Frame_Isolation
     (P    : Partition_Table;
      Cell : Cell_ID;
      F    : Hypervisor_Frame_Index)
   with
     Ghost,
     Global => null,
     Pre    => Partition_Well_Formed (P),
     Post   => not Cell_Owns_Frame (P, Cell, F);

   procedure Theorem_Disjoint_Core_Pinning
     (P      : Partition_Table;
      Cell_A : Cell_ID;
      Cell_B : Cell_ID;
      Core   : Core_ID)
   with
     Ghost,
     Global => null,
     Pre    => Partition_Well_Formed (P) and then Cell_A /= Cell_B,
     Post   => not (Cell_Owns_Core (P, Cell_A, Core) and then Cell_Owns_Core (P, Cell_B, Core));

   procedure Theorem_Dedicated_Excludes_Temporal_Sharing
     (P          : Partition_Table;
      Owner_Cell : Cell_ID;
      Other_Cell : Cell_ID;
      Core       : Core_ID)
   with
     Ghost,
     Global => null,
     Pre    => Partition_Well_Formed (P)
               and then Cell_Owns_Core (P, Owner_Cell, Core)
               and then Other_Cell /= Owner_Cell,
     Post   => not Cell_Authorized_On_Core (P, Other_Cell, Core)
               and then not Cell_Shares_Core_Fractionally (P, Other_Cell, Core);

   procedure Theorem_Single_Core_Per_Cell
     (P      : Partition_Table;
      Cell   : Cell_ID;
      Core_A : Core_ID;
      Core_B : Core_ID)
   with
     Ghost,
     Global => null,
     Pre    => Partition_Well_Formed (P)
               and then Cell_Authorized_On_Core (P, Cell, Core_A)
               and then Cell_Authorized_On_Core (P, Cell, Core_B),
     Post   => Core_A = Core_B;

end NakedHyper_Partitions;
