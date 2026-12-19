pragma SPARK_Mode (On);

with Interfaces;            use Interfaces;
with NakedHyper_Types;      use NakedHyper_Types;
with NakedHyper_Partitions; use NakedHyper_Partitions;
with NakedHyper_IOMMU;      use NakedHyper_IOMMU;
with NakedHyper_Bus;        use NakedHyper_Bus;
with NakedHyper_Crypto;     use NakedHyper_Crypto;
with NakedHyper_Lifecycle;  use NakedHyper_Lifecycle;

package NakedHyper_Control is

   --  Binary Signed Control Command Payload Layout (inside Signed Frame):
   --    Byte 1 : Opcode
   --      1  = CMD_BOOT_CELL        [1B Op, 1B Cell_ID, 8B BE Build_Seq] (10B)
   --      2  = CMD_BEGIN_RESTART    [1B Op, 1B Cell_ID]                  (2B)
   --      3  = CMD_COMPLETE_RELOAD  [1B Op, 1B Cell_ID, 1B Preserve_Arena,
   --                                 8B BE Entry_PA, 32B Actual_SHA256,
   --                                 108B Signed Cell_Manifest]          (151B)
   --      4  = CMD_CONNECT_BUS      [1B Op, 1B Ch_ID, 1B Prod, 1B Cons]  (4B)
   --      5  = CMD_ARM_FAULT_TEST   [1B Op, 1B Cell_ID] (diagnostic only)(2B)
   --      6  = CMD_SYSTEM_POWEROFF  [1B Op]                              (1B)
   --      7  = CMD_RESET_TOPOLOGY   [1B Op]                              (1B)
   --      8  = CMD_CONFIG_CORE      [1B Op, 1B Core, 1B Mode(1=Ded,2=Frac),
   --                                 1B Reserve_Share(0..99), 1B Work_Cons(0|1),
   --                                 8B BE Period_Us]                    (13B)
   --      9  = CMD_ADMIT_CELL       [1B Op, 1B Cell_ID, 1B Core,
   --                                 1B Share(1..100), 1B Flags]         (5B)
   --      10 = CMD_SET_NONCOOP      [1B Op, 1B Cell_ID, 1B Enable(0|1)]  (3B)
   Op_Boot_Cell       : constant Byte := 1;
   Op_Begin_Restart   : constant Byte := 2;
   Op_Complete_Reload : constant Byte := 3;
   Op_Connect_Bus     : constant Byte := 4;
   Op_Arm_Fault_Test  : constant Byte := 5;
   Op_System_Poweroff : constant Byte := 6;
   Op_Reset_Topology  : constant Byte := 7;
   Op_Config_Core     : constant Byte := 8;
   Op_Admit_Cell      : constant Byte := 9;
   Op_Set_NonCoop     : constant Byte := 10;

   type Control_Outcome_Kind is
     (Outcome_State_Executed,
      Outcome_Pending_HW_Reload,
      Outcome_Pending_Quiesce_Ack,
      Outcome_Authorized_Fault_Test,
      Outcome_Authorized_Poweroff,
      Outcome_Authorized_Reset_Topology,
      Outcome_Authorized_Config_Core,
      Outcome_Authorized_Admit_Cell,
      Outcome_Authorized_Set_NonCoop,
      Outcome_Rejected);

   type Verified_Reload_Request is record
      Target_Cell     : Cell_ID     := 1;
      Preserve_Arena  : Boolean     := False;
      Entry_PA        : Unsigned_64 := 0;
      Expected_SHA256 : Bytes_32    := (others => 0);
      Verified_Seq    : Unsigned_64 := 0;
   end record;

   type Verified_Sched_Request is record
      Target_Core     : Guest_Core_ID        := 1;
      Mode            : Core_Exec_Mode       := Core_Fractional;
      Period_Us       : Sched_Period_Us      := 1_000;
      Reserve_Share   : Reserve_CPU_Share    := 5;
      Work_Conserving : Boolean              := False;
      Target_Cell     : Cell_ID              := 1;
      Share           : Valid_Cell_CPU_Share := 10;
      Use_V2          : Boolean              := False;
      NonCoop         : Boolean              := False;
   end record;

   --  Single-call host state-machine executor (preserved 100% compatible with
   --  existing host unit, property & fuzz test suites).
   procedure Execute_Signed_Control_Frame
     (H            : in out Hypervisor_State;
      Signed_Frame : Byte_Array;
      Status       : out Status_Code)
   with
     Global => null,
     Pre    => Hypervisor_Well_Formed (H)
               and then Signed_Frame'Length <= Max_Signed_Ctrl_Len
               and then (for all C in Cell_ID => H.Cells (C).Epoch < Unsigned_64'Last)
               and then (for all Ch in Channel_ID => H.Bus.Channels (Ch).Epoch < Unsigned_64'Last),
     Post   => Hypervisor_Well_Formed (H)
               and then (if Status in Status_Auth_Failed | Status_Replay_Detected then
                            H = H'Old
                         elsif Status = Status_OK then
                            H.Last_Nonce > H'Old.Last_Nonce);

   --  Two-phase hardware-safe control authenticator & dispatcher (V1 signature
   --  preserved 100% compatible with all existing callers & test suites).
   procedure Authorize_Signed_Control_Frame
     (H                  : in out Hypervisor_State;
      Signed_Frame       : Byte_Array;
      Allow_Fault_Inject : Boolean;
      Outcome            : out Control_Outcome_Kind;
      Target_Cell_Out    : out Cell_ID;
      Reload_Req_Out     : out Verified_Reload_Request;
      Status             : out Status_Code)
   with
     Global => null,
     Pre    => Hypervisor_Well_Formed (H)
               and then Signed_Frame'Length <= Max_Signed_Ctrl_Len
               and then (for all C in Cell_ID => H.Cells (C).Epoch < Unsigned_64'Last)
               and then (for all Ch in Channel_ID => H.Bus.Channels (Ch).Epoch < Unsigned_64'Last),
     Post   => Hypervisor_Well_Formed (H)
               and then H.Provider_PK = H'Old.Provider_PK
               and then H.Partitions = H'Old.Partitions
               and then (for all C in Cell_ID => H.Cells (C).Epoch >= H'Old.Cells (C).Epoch)
               and then
               (if Status in Status_Auth_Failed | Status_Replay_Detected then
                   Outcome = Outcome_Rejected and then H = H'Old
                else
                   H.Last_Nonce > H'Old.Last_Nonce)
               and then
               (if Outcome = Outcome_Pending_Quiesce_Ack then
                   Status = Status_OK
                   and then H.Cells (Target_Cell_Out).State = Cell_Restarting
                   and then not H.Cells (Target_Cell_Out).Code_Scrubbed
                   and then All_Cell_Devices_Quiesced (H.IOMMU, Target_Cell_Out))
               and then
               (if Outcome = Outcome_Pending_HW_Reload then
                   Status = Status_OK
                   and then Reload_Req_Out.Target_Cell = Target_Cell_Out
                   and then H.Cells (Target_Cell_Out).State = Cell_Restarting
                   and then not H.Cells (Target_Cell_Out).Code_Scrubbed
                   and then All_Cell_Devices_Quiesced (H.IOMMU, Target_Cell_Out)
                   and then Reload_Req_Out.Verified_Seq > H.Cells (Target_Cell_Out).Installed_Seq)
               and then
               (if Outcome = Outcome_Authorized_Fault_Test then
                   Status = Status_OK and then Allow_Fault_Inject)
               and then
               (if Outcome = Outcome_Authorized_Poweroff then
                   Status = Status_OK);

   --  Extended authenticator supporting fractional/dedicated core scheduling,
   --  dynamic multi-cell admission control (opcodes 7..10), and all lifecycle ops.
   procedure Authorize_Signed_Control_Frame_Ex
     (H                  : in out Hypervisor_State;
      Signed_Frame       : Byte_Array;
      Allow_Fault_Inject : Boolean;
      Outcome            : out Control_Outcome_Kind;
      Target_Cell_Out    : out Cell_ID;
      Reload_Req_Out     : out Verified_Reload_Request;
      Sched_Req_Out      : out Verified_Sched_Request;
      Status             : out Status_Code)
   with
     Global => null,
     Pre    => Hypervisor_Well_Formed (H)
               and then Signed_Frame'Length <= Max_Signed_Ctrl_Len
               and then (for all C in Cell_ID => H.Cells (C).Epoch < Unsigned_64'Last)
               and then (for all Ch in Channel_ID => H.Bus.Channels (Ch).Epoch < Unsigned_64'Last),
     Post   => Hypervisor_Well_Formed (H)
               and then H.Provider_PK = H'Old.Provider_PK
               and then H.Partitions = H'Old.Partitions
               and then (for all C in Cell_ID => H.Cells (C).Epoch >= H'Old.Cells (C).Epoch)
               and then
               (if Status in Status_Auth_Failed | Status_Replay_Detected then
                   Outcome = Outcome_Rejected and then H = H'Old
                else
                   H.Last_Nonce > H'Old.Last_Nonce)
               and then
               (if Outcome = Outcome_Pending_Quiesce_Ack then
                   Status = Status_OK
                   and then H.Cells (Target_Cell_Out).State = Cell_Restarting
                   and then not H.Cells (Target_Cell_Out).Code_Scrubbed
                   and then All_Cell_Devices_Quiesced (H.IOMMU, Target_Cell_Out))
               and then
               (if Outcome = Outcome_Pending_HW_Reload then
                   Status = Status_OK
                   and then Reload_Req_Out.Target_Cell = Target_Cell_Out
                   and then H.Cells (Target_Cell_Out).State = Cell_Restarting
                   and then not H.Cells (Target_Cell_Out).Code_Scrubbed
                   and then All_Cell_Devices_Quiesced (H.IOMMU, Target_Cell_Out)
                   and then Reload_Req_Out.Verified_Seq > H.Cells (Target_Cell_Out).Installed_Seq)
               and then
               (if Outcome = Outcome_Authorized_Fault_Test then
                   Status = Status_OK and then Allow_Fault_Inject)
               and then
               (if Outcome = Outcome_Authorized_Poweroff then
                   Status = Status_OK)
               and then
               (if Outcome = Outcome_Authorized_Reset_Topology then
                   Status = Status_OK)
               and then
               (if Outcome = Outcome_Authorized_Config_Core then
                   Status = Status_OK
                   and then Sched_Req_Out.Mode in Core_Dedicated | Core_Fractional)
               and then
               (if Outcome = Outcome_Authorized_Admit_Cell then
                   Status = Status_OK
                   and then Sched_Req_Out.Target_Cell = Target_Cell_Out)
               and then
               (if Outcome = Outcome_Authorized_Set_NonCoop then
                   Status = Status_OK
                   and then Sched_Req_Out.Target_Cell = Target_Cell_Out);

   --  Phase 2 of hardware-safe live reload: called ONLY AFTER physical Code_Frame
   --  and Data_Frame have been scrubbed, loaded, and post-load SHA-256 verified!
   procedure Commit_Verified_Cell_Reload
     (H              : in out Hypervisor_State;
      Cell           : Cell_ID;
      Preserve_Arena : Boolean;
      Verified_Entry : Unsigned_64;
      Verified_Seq   : Unsigned_64;
      Status         : out Status_Code)
   with
     Global => null,
     Pre    => Hypervisor_Well_Formed (H)
               and then H.Cells (Cell).State = Cell_Restarting
               and then All_Cell_Devices_Quiesced (H.IOMMU, Cell)
               and then Verified_Seq > H.Cells (Cell).Installed_Seq
               and then H.Cells (Cell).Epoch < Unsigned_64'Last,
     Post   => Hypervisor_Well_Formed (H)
               and then H.Provider_PK = H'Old.Provider_PK
               and then H.Last_Nonce = H'Old.Last_Nonce
               and then H.Partitions = H'Old.Partitions
               and then H.Bus = H'Old.Bus
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then H.Cells (Other) = H'Old.Cells (Other)))
               and then (if Status = Status_OK then
                            H.Cells (Cell).State = Cell_Running
                            and then H.Cells (Cell).Epoch = H'Old.Cells (Cell).Epoch + 1
                            and then H.Cells (Cell).Installed_Seq = Verified_Seq
                            and then H.Cells (Cell).Entry_PA = Verified_Entry
                         else
                            H.Cells (Cell).State = Cell_Restarting
                            and then H.Cells (Cell).Epoch = H'Old.Cells (Cell).Epoch
                            and then not H.Cells (Cell).Code_Scrubbed
                            and then All_Cell_Devices_Quiesced (H.IOMMU, Cell));

end NakedHyper_Control;
