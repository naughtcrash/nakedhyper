pragma SPARK_Mode (On);

with Interfaces;            use Interfaces;
with NakedHyper_Types;      use NakedHyper_Types;
with NakedHyper_Partitions; use NakedHyper_Partitions;

package NakedHyper_IOMMU is

   type Device_Entry is record
      Assigned    : Boolean     := False;
      Owner       : Opt_Cell_ID := No_Cell;
      HW_Slot_ID  : Unsigned_32 := 0; --  PCIe BDF or VirtIO-MMIO base tag
      DMA_Enabled : Boolean     := False;
   end record;

   type Device_Array is array (Device_ID) of Device_Entry;

   type IOMMU_Table is record
      Devices : Device_Array := (others => (others => <>));
   end record;

   function Device_Well_Formed (D : Device_Entry) return Boolean is
     (if not D.Assigned then
         D.Owner = No_Cell and then not D.DMA_Enabled
      else
         D.Owner in Cell_ID);

   function IOMMU_Well_Formed (T : IOMMU_Table) return Boolean is
     (for all Dev in Device_ID => Device_Well_Formed (T.Devices (Dev)));

   function All_Cell_Devices_Quiesced (T : IOMMU_Table; Cell : Cell_ID) return Boolean is
     (for all Dev in Device_ID =>
        (if T.Devices (Dev).Assigned and then T.Devices (Dev).Owner = Cell then
            not T.Devices (Dev).DMA_Enabled));

   procedure Init_IOMMU (T : out IOMMU_Table)
   with
     Global => null,
     Post   => IOMMU_Well_Formed (T)
               and then (for all Dev in Device_ID =>
                           not T.Devices (Dev).Assigned
                           and then not T.Devices (Dev).DMA_Enabled);

   procedure Assign_Device
     (T          : in out IOMMU_Table;
      Dev        : Device_ID;
      Cell       : Cell_ID;
      HW_Slot_ID : Unsigned_32;
      Status     : out Status_Code)
   with
     Global => null,
     Pre    => IOMMU_Well_Formed (T),
     Post   => IOMMU_Well_Formed (T)
               and then (if T'Old.Devices (Dev).Assigned then
                            Status = Status_Resource_Busy and then T = T'Old
                         else
                            Status = Status_OK
                            and then T.Devices (Dev).Assigned
                            and then T.Devices (Dev).Owner = Cell
                            and then not T.Devices (Dev).DMA_Enabled
                            and then (for all K in Device_ID =>
                                        (if K /= Dev then T.Devices (K) = T'Old.Devices (K))));

   procedure Enable_Cell_Devices
     (T    : in out IOMMU_Table;
      Cell : Cell_ID)
   with
     Global => null,
     Pre    => IOMMU_Well_Formed (T),
     Post   => IOMMU_Well_Formed (T)
               and then (for all Dev in Device_ID =>
                           (if T'Old.Devices (Dev).Assigned
                               and then T'Old.Devices (Dev).Owner = Cell
                            then
                               T.Devices (Dev).Assigned
                               and then T.Devices (Dev).Owner = Cell
                               and then T.Devices (Dev).DMA_Enabled
                            else
                               T.Devices (Dev) = T'Old.Devices (Dev)));

   procedure Quiesce_Cell_Devices
     (T    : in out IOMMU_Table;
      Cell : Cell_ID)
   with
     Global => null,
     Pre    => IOMMU_Well_Formed (T),
     Post   => IOMMU_Well_Formed (T)
               and then All_Cell_Devices_Quiesced (T, Cell)
               and then (for all Dev in Device_ID =>
                           (if T'Old.Devices (Dev).Assigned
                               and then T'Old.Devices (Dev).Owner = Cell
                            then
                               T.Devices (Dev).Assigned
                               and then T.Devices (Dev).Owner = Cell
                               and then not T.Devices (Dev).DMA_Enabled
                            else
                               T.Devices (Dev) = T'Old.Devices (Dev)));

   procedure Release_Cell_Devices
     (T    : in out IOMMU_Table;
      Cell : Cell_ID)
   with
     Global => null,
     Pre    => IOMMU_Well_Formed (T),
     Post   => IOMMU_Well_Formed (T)
               and then All_Cell_Devices_Quiesced (T, Cell)
               and then (for all Dev in Device_ID =>
                           (if T'Old.Devices (Dev).Owner = Cell then
                               not T.Devices (Dev).Assigned
                               and then T.Devices (Dev).Owner = No_Cell
                               and then not T.Devices (Dev).DMA_Enabled
                            else
                               T.Devices (Dev) = T'Old.Devices (Dev)));

   --  IOMMU Hardware DMA Gate Model:
   --  Proves a device DMA transaction is permitted ONLY when:
   --    1. The device is assigned and DMA_Enabled = True (not quiesced).
   --    2. Target Frame is strictly owned by that device's Owner Cell (never Hypervisor, never Cell B).
   --    3. Write DMA targets only Normal WB Read-Write frames.
   function Authorize_DMA_Transfer
     (T            : IOMMU_Table;
      P            : Partition_Table;
      Dev          : Device_ID;
      Target_Frame : Frame_Index;
      Is_Write     : Boolean) return Boolean
   with
     Global => null,
     Pre    => IOMMU_Well_Formed (T) and then Partition_Well_Formed (P),
     Post   => (if Authorize_DMA_Transfer'Result then
                   Target_Frame not in Hypervisor_Frame_Index
                   and then T.Devices (Dev).Assigned
                   and then T.Devices (Dev).DMA_Enabled
                   and then Cell_Owns_Frame (P, T.Devices (Dev).Owner, Target_Frame)
                   and then (if Is_Write then P.Frames (Target_Frame).Perm = Perm_RW));

end NakedHyper_IOMMU;
