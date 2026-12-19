pragma SPARK_Mode (On);

package body NakedHyper_Lifecycle is

   procedure Init_Hypervisor
     (H           : out Hypervisor_State;
      Provider_PK : Bytes_32)
   is
   begin
      Init_Partitions (H.Partitions);
      Init_IOMMU (H.IOMMU);
      Init_Bus (H.Bus);
      H.Cells := (others => (State          => Cell_Unconfigured,
                             CPU_Share      => Max_CPU_Share_Units,
                             Epoch          => 0,
                             Installed_Seq  => 0,
                             Entry_PA       => 0,
                             Fault_Count    => 0,
                             Last_Fault_Syn => 0,
                             Code_Scrubbed  => False,
                             Arena_Valid    => False));
      H.Provider_PK := Provider_PK;
      H.Last_Nonce  := 0;
   end Init_Hypervisor;

   procedure Configure_Static_Cell
     (H          : in out Hypervisor_State;
      Cell       : Cell_ID;
      Core       : Guest_Core_ID;
      Code_Frame : Allocatable_Frame_Index;
      Data_Frame : Allocatable_Frame_Index;
      Entry_PA   : Unsigned_64;
      Status     : out Status_Code)
   is
      St : Status_Code;
   begin
      if H.Cells (Cell).State /= Cell_Unconfigured then
         Status := Status_Invalid_State;
         return;
      end if;

      if H.Partitions.Core_Modes (Core) /= Core_Unassigned
        or else H.Partitions.Cell_Cores (Cell) /= No_Core
        or else H.Partitions.Frames (Code_Frame).Kind /= Frame_Free
        or else H.Partitions.Frames (Data_Frame).Kind /= Frame_Free
      then
         Status := Status_Resource_Busy;
         return;
      end if;

      Assign_Core (H.Partitions, Cell, Core, St);
      pragma Assert (St = Status_OK);

      Allocate_Cell_Frame
        (H.Partitions, Cell, Code_Frame, Perm_RX, Mem_Normal_WB, False, St);
      pragma Assert (St = Status_OK);

      Allocate_Cell_Frame
        (H.Partitions, Cell, Data_Frame, Perm_RW, Mem_Normal_WB, True, St);
      pragma Assert (St = Status_OK);

      H.Cells (Cell).State         := Cell_Stopped;
      H.Cells (Cell).CPU_Share     := Max_CPU_Share_Units;
      H.Cells (Cell).Entry_PA      := Entry_PA;
      H.Cells (Cell).Code_Scrubbed := True;
      H.Cells (Cell).Arena_Valid   := False;
      Status := Status_OK;
   end Configure_Static_Cell;

   procedure Configure_Fractional_Cell
     (H          : in out Hypervisor_State;
      Cell       : Cell_ID;
      Core       : Guest_Core_ID;
      CPU_Share  : Valid_Cell_CPU_Share;
      Code_Frame : Allocatable_Frame_Index;
      Data_Frame : Allocatable_Frame_Index;
      Entry_PA   : Unsigned_64;
      Status     : out Status_Code)
   is
      St : Status_Code;
   begin
      if H.Cells (Cell).State /= Cell_Unconfigured then
         Status := Status_Invalid_State;
         return;
      end if;

      if H.Partitions.Core_Modes (Core) = Core_Dedicated
        or else H.Partitions.Cell_Cores (Cell) /= No_Core
        or else H.Partitions.Frames (Code_Frame).Kind /= Frame_Free
        or else H.Partitions.Frames (Data_Frame).Kind /= Frame_Free
      then
         Status := Status_Resource_Busy;
         return;
      end if;

      Assign_Fractional_Core (H.Partitions, Cell, Core, St);
      pragma Assert (St = Status_OK);

      Allocate_Cell_Frame
        (H.Partitions, Cell, Code_Frame, Perm_RX, Mem_Normal_WB, False, St);
      pragma Assert (St = Status_OK);

      Allocate_Cell_Frame
        (H.Partitions, Cell, Data_Frame, Perm_RW, Mem_Normal_WB, True, St);
      pragma Assert (St = Status_OK);

      H.Cells (Cell).State         := Cell_Stopped;
      H.Cells (Cell).CPU_Share     := CPU_Share;
      H.Cells (Cell).Entry_PA      := Entry_PA;
      H.Cells (Cell).Code_Scrubbed := True;
      H.Cells (Cell).Arena_Valid   := False;
      Status := Status_OK;
   end Configure_Fractional_Cell;

   procedure Boot_Configured_Cell
     (H         : in out Hypervisor_State;
      Cell      : Cell_ID;
      Build_Seq : Unsigned_64;
      Status    : out Status_Code)
   is
   begin
      if H.Cells (Cell).State /= Cell_Stopped then
         Status := Status_Invalid_State;
         return;
      end if;

      if not H.Cells (Cell).Code_Scrubbed then
         Status := Status_Not_Scrubbed;
         return;
      end if;

      if not Cell_Has_Any_Core (H.Partitions, Cell)
        or else not Cell_Has_Any_Code_Frame (H.Partitions, Cell)
      then
         Status := Status_Invalid_State;
         return;
      end if;

      if Build_Seq <= H.Cells (Cell).Installed_Seq then
         Status := Status_Rollback_Blocked;
         return;
      end if;

      Enable_Cell_Devices (H.IOMMU, Cell);
      H.Cells (Cell).Epoch         := H.Cells (Cell).Epoch + 1;
      H.Cells (Cell).Installed_Seq := Build_Seq;
      H.Cells (Cell).State         := Cell_Running;
      Status := Status_OK;
   end Boot_Configured_Cell;

   procedure Trap_Cell_Fault
     (H        : in out Hypervisor_State;
      Cell     : Cell_ID;
      Syndrome : Unsigned_64)
   is
   begin
      Quiesce_Cell_Devices (H.IOMMU, Cell);
      H.Cells (Cell).State          := Cell_Faulted;
      H.Cells (Cell).Fault_Count    := H.Cells (Cell).Fault_Count + 1;
      H.Cells (Cell).Last_Fault_Syn := Syndrome;
      H.Cells (Cell).Code_Scrubbed  := False;
   end Trap_Cell_Fault;

   procedure Begin_Cell_Restart
     (H      : in out Hypervisor_State;
      Cell   : Cell_ID;
      Status : out Status_Code)
   is
   begin
      if H.Cells (Cell).State not in Cell_Running | Cell_Faulted | Cell_Stopped then
         Status := Status_Invalid_State;
         return;
      end if;

      Quiesce_Cell_Devices (H.IOMMU, Cell);
      Bus_Notify_Cell_Restart (H.Bus, Cell);
      H.Cells (Cell).State         := Cell_Restarting;
      H.Cells (Cell).Code_Scrubbed := False;
      Status := Status_OK;
   end Begin_Cell_Restart;

   procedure Mark_Cell_Frames_Scrubbed
     (H              : in out Hypervisor_State;
      Cell           : Cell_ID;
      Preserve_Arena : Boolean;
      Status         : out Status_Code)
   is
   begin
      if H.Cells (Cell).State /= Cell_Restarting then
         Status := Status_Invalid_State;
         return;
      end if;

      H.Cells (Cell).Code_Scrubbed := True;
      if not Preserve_Arena then
         H.Cells (Cell).Arena_Valid := False;
      end if;
      Status := Status_OK;
   end Mark_Cell_Frames_Scrubbed;

   procedure Complete_Cell_Reload_And_Boot
     (H             : in out Hypervisor_State;
      Cell          : Cell_ID;
      New_Entry_PA  : Unsigned_64;
      New_Build_Seq : Unsigned_64;
      Status        : out Status_Code)
   is
   begin
      if H.Cells (Cell).State /= Cell_Restarting then
         Status := Status_Invalid_State;
         return;
      end if;

      if not All_Cell_Devices_Quiesced (H.IOMMU, Cell) then
         Status := Status_DMA_Not_Quiesced;
         return;
      end if;

      if not H.Cells (Cell).Code_Scrubbed then
         Status := Status_Not_Scrubbed;
         return;
      end if;

      if not Cell_Has_Any_Core (H.Partitions, Cell)
        or else not Cell_Has_Any_Code_Frame (H.Partitions, Cell)
      then
         Status := Status_Invalid_State;
         return;
      end if;

      if New_Build_Seq <= H.Cells (Cell).Installed_Seq then
         Status := Status_Rollback_Blocked;
         return;
      end if;

      Enable_Cell_Devices (H.IOMMU, Cell);
      H.Cells (Cell).Entry_PA      := New_Entry_PA;
      H.Cells (Cell).Installed_Seq := New_Build_Seq;
      H.Cells (Cell).Epoch         := H.Cells (Cell).Epoch + 1;
      H.Cells (Cell).State         := Cell_Running;
      Status := Status_OK;
   end Complete_Cell_Reload_And_Boot;

   procedure Mark_Cell_Arena_Initialized
     (H    : in out Hypervisor_State;
      Cell : Cell_ID)
   is
   begin
      H.Cells (Cell).Arena_Valid := True;
   end Mark_Cell_Arena_Initialized;

end NakedHyper_Lifecycle;
