pragma SPARK_Mode (On);

package body NakedHyper_Partitions is

   procedure Init_Partitions (P : out Partition_Table) is
   begin
      P.Core_Owners := (others => No_Cell);
      P.Core_Modes  := (others => Core_Unassigned);
      P.Cell_Cores  := (others => No_Core);
      P.Frames := (others => (Kind     => Frame_Free,
                              Owner    => No_Cell,
                              Perm     => Perm_None,
                              Attr     => Mem_Normal_WB,
                              Is_Arena => False));
      for F in Hypervisor_Frame_Index loop
         P.Frames (F) := (Kind     => Frame_Hypervisor,
                          Owner    => No_Cell,
                          Perm     => Perm_RW,
                          Attr     => Mem_Normal_WB,
                          Is_Arena => False);
         pragma Loop_Invariant
           (for all K in 0 .. F =>
              Frame_Well_Formed (K, P.Frames (K))
              and then P.Frames (K).Kind = Frame_Hypervisor
              and then P.Frames (K).Owner = No_Cell);
         pragma Loop_Invariant
           (for all K in Allocatable_Frame_Index =>
              P.Frames (K).Kind = Frame_Free and then P.Frames (K).Owner = No_Cell);
      end loop;
   end Init_Partitions;

   procedure Assign_Core
     (P      : in out Partition_Table;
      Cell   : Cell_ID;
      Core   : Guest_Core_ID;
      Status : out Status_Code)
   is
   begin
      if P.Core_Modes (Core) /= Core_Unassigned
        or else P.Cell_Cores (Cell) /= No_Core
      then
         Status := Status_Resource_Busy;
         return;
      end if;
      P.Core_Modes (Core)  := Core_Dedicated;
      P.Core_Owners (Core) := Cell;
      P.Cell_Cores (Cell)  := Core;
      Status := Status_OK;
   end Assign_Core;

   procedure Configure_Fractional_Core
     (P      : in out Partition_Table;
      Core   : Guest_Core_ID;
      Status : out Status_Code)
   is
   begin
      if P.Core_Modes (Core) = Core_Dedicated then
         Status := Status_Resource_Busy;
         return;
      end if;
      P.Core_Modes (Core) := Core_Fractional;
      Status := Status_OK;
   end Configure_Fractional_Core;

   procedure Assign_Fractional_Core
     (P      : in out Partition_Table;
      Cell   : Cell_ID;
      Core   : Guest_Core_ID;
      Status : out Status_Code)
   is
   begin
      if P.Core_Modes (Core) = Core_Dedicated
        or else P.Cell_Cores (Cell) /= No_Core
      then
         Status := Status_Resource_Busy;
         return;
      end if;
      P.Core_Modes (Core) := Core_Fractional;
      P.Cell_Cores (Cell) := Core;
      Status := Status_OK;
   end Assign_Fractional_Core;

   procedure Release_Cell_Cores
     (P    : in out Partition_Table;
      Cell : Cell_ID)
   is
      Orig_Owners : constant Core_Owner_Array := P.Core_Owners with Ghost;
      Orig_Modes  : constant Core_Mode_Array  := P.Core_Modes  with Ghost;
   begin
      P.Cell_Cores (Cell) := No_Core;
      for K in Guest_Core_ID loop
         if P.Core_Owners (K) = Cell then
            P.Core_Owners (K) := No_Cell;
            P.Core_Modes (K)  := Core_Unassigned;
         end if;
         pragma Loop_Invariant (P.Core_Owners (Hypervisor_BSP_Core) = No_Cell);
         pragma Loop_Invariant (P.Core_Modes (Hypervisor_BSP_Core) = Core_Unassigned);
         pragma Loop_Invariant
           (for all J in 1 .. K =>
              (if Orig_Owners (J) = Cell then
                  P.Core_Owners (J) = No_Cell
                  and then P.Core_Modes (J) = Core_Unassigned
               else
                  P.Core_Owners (J) = Orig_Owners (J)
                  and then P.Core_Modes (J) = Orig_Modes (J)));
         pragma Loop_Invariant
           (for all J in Core_ID =>
              (if J > K then
                  P.Core_Owners (J) = Orig_Owners (J)
                  and then P.Core_Modes (J) = Orig_Modes (J)));
      end loop;
   end Release_Cell_Cores;

   procedure Allocate_Cell_Frame
     (P        : in out Partition_Table;
      Cell     : Cell_ID;
      Frame    : Allocatable_Frame_Index;
      Perm     : Mem_Perm;
      Attr     : Mem_Attr;
      Is_Arena : Boolean;
      Status   : out Status_Code)
   is
   begin
      if Perm = Perm_None
        or else (Attr = Mem_Device_MMIO and then Perm = Perm_RX)
        or else (Is_Arena and then (Perm /= Perm_RW or else Attr /= Mem_Normal_WB))
      then
         Status := Status_Permission_Denied;
         return;
      end if;

      if P.Frames (Frame).Kind /= Frame_Free then
         Status := Status_Resource_Busy;
         return;
      end if;

      P.Frames (Frame) :=
        (Kind     => Frame_Cell,
         Owner    => Cell,
         Perm     => Perm,
         Attr     => Attr,
         Is_Arena => Is_Arena);
      Status := Status_OK;
   end Allocate_Cell_Frame;

   procedure Release_Cell_Frames
     (P              : in out Partition_Table;
      Cell           : Cell_ID;
      Preserve_Arena : Boolean)
   is
      Orig : constant Frame_Array := P.Frames with Ghost;
   begin
      for F in Allocatable_Frame_Index loop
         if P.Frames (F).Kind = Frame_Cell
           and then P.Frames (F).Owner = Cell
           and then not (Preserve_Arena and then P.Frames (F).Is_Arena)
         then
            P.Frames (F) :=
              (Kind     => Frame_Free,
               Owner    => No_Cell,
               Perm     => Perm_None,
               Attr     => Mem_Normal_WB,
               Is_Arena => False);
         end if;
         pragma Loop_Invariant
           (for all K in Hypervisor_Frame_Index => P.Frames (K) = Orig (K));
         pragma Loop_Invariant
           (for all K in Hypervisor_Reserved_Frames .. F =>
              Frame_Well_Formed (K, P.Frames (K))
              and then
              (if Orig (K).Kind = Frame_Cell
                  and then Orig (K).Owner = Cell
                  and then not (Preserve_Arena and then Orig (K).Is_Arena)
               then
                  P.Frames (K).Kind = Frame_Free
                  and then P.Frames (K).Owner = No_Cell
                  and then P.Frames (K).Perm = Perm_None
               else
                  P.Frames (K) = Orig (K)));
         pragma Loop_Invariant
           (for all K in Frame_Index =>
              (if K > F then P.Frames (K) = Orig (K)));
      end loop;
   end Release_Cell_Frames;

   procedure Theorem_Disjoint_Cell_Memory
     (P      : Partition_Table;
      Cell_A : Cell_ID;
      Cell_B : Cell_ID;
      F      : Frame_Index)
   is
   begin
      null;
   end Theorem_Disjoint_Cell_Memory;

   procedure Theorem_Hypervisor_Frame_Isolation
     (P    : Partition_Table;
      Cell : Cell_ID;
      F    : Hypervisor_Frame_Index)
   is
   begin
      null;
   end Theorem_Hypervisor_Frame_Isolation;

   procedure Theorem_Disjoint_Core_Pinning
     (P      : Partition_Table;
      Cell_A : Cell_ID;
      Cell_B : Cell_ID;
      Core   : Core_ID)
   is
   begin
      null;
   end Theorem_Disjoint_Core_Pinning;

   procedure Theorem_Dedicated_Excludes_Temporal_Sharing
     (P          : Partition_Table;
      Owner_Cell : Cell_ID;
      Other_Cell : Cell_ID;
      Core       : Core_ID)
   is
   begin
      null;
   end Theorem_Dedicated_Excludes_Temporal_Sharing;

   procedure Theorem_Single_Core_Per_Cell
     (P      : Partition_Table;
      Cell   : Cell_ID;
      Core_A : Core_ID;
      Core_B : Core_ID)
   is
   begin
      null;
   end Theorem_Single_Core_Per_Cell;

end NakedHyper_Partitions;
