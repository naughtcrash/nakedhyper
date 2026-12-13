pragma SPARK_Mode (On);

package body NakedHyper_IOMMU is

   procedure Init_IOMMU (T : out IOMMU_Table) is
   begin
      T.Devices := (others => (Assigned    => False,
                               Owner       => No_Cell,
                               HW_Slot_ID  => 0,
                               DMA_Enabled => False));
   end Init_IOMMU;

   procedure Assign_Device
     (T          : in out IOMMU_Table;
      Dev        : Device_ID;
      Cell       : Cell_ID;
      HW_Slot_ID : Unsigned_32;
      Status     : out Status_Code)
   is
   begin
      if T.Devices (Dev).Assigned then
         Status := Status_Resource_Busy;
         return;
      end if;

      T.Devices (Dev) :=
        (Assigned    => True,
         Owner       => Cell,
         HW_Slot_ID  => HW_Slot_ID,
         DMA_Enabled => False);
      Status := Status_OK;
   end Assign_Device;

   procedure Enable_Cell_Devices
     (T    : in out IOMMU_Table;
      Cell : Cell_ID)
   is
      Orig : constant Device_Array := T.Devices with Ghost;
   begin
      for Dev in Device_ID loop
         if T.Devices (Dev).Assigned and then T.Devices (Dev).Owner = Cell then
            T.Devices (Dev).DMA_Enabled := True;
         end if;
         pragma Loop_Invariant
           (for all K in 1 .. Dev =>
              Device_Well_Formed (T.Devices (K))
              and then
              (if Orig (K).Assigned and then Orig (K).Owner = Cell then
                  T.Devices (K).Assigned
                  and then T.Devices (K).Owner = Cell
                  and then T.Devices (K).DMA_Enabled
               else
                  T.Devices (K) = Orig (K)));
         pragma Loop_Invariant
           (for all K in Device_ID =>
              (if K > Dev then T.Devices (K) = Orig (K)));
      end loop;
   end Enable_Cell_Devices;

   procedure Quiesce_Cell_Devices
     (T    : in out IOMMU_Table;
      Cell : Cell_ID)
   is
      Orig : constant Device_Array := T.Devices with Ghost;
   begin
      for Dev in Device_ID loop
         if T.Devices (Dev).Assigned and then T.Devices (Dev).Owner = Cell then
            T.Devices (Dev).DMA_Enabled := False;
         end if;
         pragma Loop_Invariant
           (for all K in 1 .. Dev =>
              Device_Well_Formed (T.Devices (K))
              and then
              (if Orig (K).Assigned and then Orig (K).Owner = Cell then
                  T.Devices (K).Assigned
                  and then T.Devices (K).Owner = Cell
                  and then not T.Devices (K).DMA_Enabled
               else
                  T.Devices (K) = Orig (K)));
         pragma Loop_Invariant
           (for all K in Device_ID =>
              (if K > Dev then T.Devices (K) = Orig (K)));
      end loop;
   end Quiesce_Cell_Devices;

   procedure Release_Cell_Devices
     (T    : in out IOMMU_Table;
      Cell : Cell_ID)
   is
      Orig : constant Device_Array := T.Devices with Ghost;
   begin
      for Dev in Device_ID loop
         if T.Devices (Dev).Owner = Cell then
            T.Devices (Dev) :=
              (Assigned    => False,
               Owner       => No_Cell,
               HW_Slot_ID  => 0,
               DMA_Enabled => False);
         end if;
         pragma Loop_Invariant
           (for all K in 1 .. Dev =>
              Device_Well_Formed (T.Devices (K))
              and then
              (if Orig (K).Owner = Cell then
                  not T.Devices (K).Assigned
                  and then T.Devices (K).Owner = No_Cell
                  and then not T.Devices (K).DMA_Enabled
               else
                  T.Devices (K) = Orig (K)));
         pragma Loop_Invariant
           (for all K in Device_ID =>
              (if K > Dev then T.Devices (K) = Orig (K)));
      end loop;
   end Release_Cell_Devices;

   function Authorize_DMA_Transfer
     (T            : IOMMU_Table;
      P            : Partition_Table;
      Dev          : Device_ID;
      Target_Frame : Frame_Index;
      Is_Write     : Boolean) return Boolean
   is
      Owner_Cell : Opt_Cell_ID;
   begin
      if not T.Devices (Dev).Assigned or else not T.Devices (Dev).DMA_Enabled then
         return False;
      end if;

      Owner_Cell := T.Devices (Dev).Owner;
      if not Cell_Owns_Frame (P, Owner_Cell, Target_Frame) then
         return False;
      end if;

      if Is_Write and then P.Frames (Target_Frame).Perm /= Perm_RW then
         return False;
      end if;

      return True;
   end Authorize_DMA_Transfer;

end NakedHyper_IOMMU;
