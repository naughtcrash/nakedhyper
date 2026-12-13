pragma SPARK_Mode (On);

package body NakedHyper_Partitions is

   procedure Init_Partitions (P : out Partition_Table) is
   begin
      P.Core_Owners := (others => No_Cell);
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
      if P.Core_Owners (Core) /= No_Cell then
         Status := Status_Resource_Busy;
         return;
      end if;
      P.Core_Owners (Core) := Cell;
      Status := Status_OK;
   end Assign_Core;

   procedure Release_Cell_Cores
     (P    : in out Partition_Table;
      Cell : Cell_ID)
   is
      Orig : constant Core_Owner_Array := P.Core_Owners with Ghost;
   begin
      for K in Guest_Core_ID loop
         if P.Core_Owners (K) = Cell then
            P.Core_Owners (K) := No_Cell;
         end if;
         pragma Loop_Invariant (P.Core_Owners (Hypervisor_BSP_Core) = No_Cell);
         pragma Loop_Invariant
           (for all J in 1 .. K =>
              (if Orig (J) = Cell then P.Core_Owners (J) = No_Cell
               else P.Core_Owners (J) = Orig (J)));
         pragma Loop_Invariant
           (for all J in Core_ID =>
              (if J > K then P.Core_Owners (J) = Orig (J)));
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
      pragma Unreferenced (P, Cell_A, Cell_B, F);
   begin
      null;
   end Theorem_Disjoint_Cell_Memory;

   procedure Theorem_Hypervisor_Frame_Isolation
     (P    : Partition_Table;
      Cell : Cell_ID;
      F    : Hypervisor_Frame_Index)
   is
      pragma Unreferenced (P, Cell, F);
   begin
      null;
   end Theorem_Hypervisor_Frame_Isolation;

   procedure Theorem_Disjoint_Core_Pinning
     (P      : Partition_Table;
      Cell_A : Cell_ID;
      Cell_B : Cell_ID;
      Core   : Core_ID)
   is
      pragma Unreferenced (P, Cell_A, Cell_B, Core);
   begin
      null;
   end Theorem_Disjoint_Core_Pinning;

end NakedHyper_Partitions;
