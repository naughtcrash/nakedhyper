pragma SPARK_Mode (On);

with Interfaces;           use Interfaces;
with NakedHyper_Types;     use NakedHyper_Types;
with NakedHyper_Crypto;    use NakedHyper_Crypto;
with NakedHyper_Lifecycle; use NakedHyper_Lifecycle;

package NakedHyper_Control is

   --  Binary Signed Control Command Payload Layout (inside Signed Frame):
   --    Byte 1 : Opcode
   --      1 = CMD_BOOT_CELL        [1B Op, 1B Cell_ID, 8B BE Build_Seq] (10B)
   --      2 = CMD_BEGIN_RESTART    [1B Op, 1B Cell_ID]                  (2B)
   --      3 = CMD_COMPLETE_RELOAD  [1B Op, 1B Cell_ID, 1B Preserve_Arena,
   --                                8B BE Entry_PA, 32B Actual_SHA256,
   --                                108B Signed Cell_Manifest]          (151B)
   --      4 = CMD_CONNECT_BUS      [1B Op, 1B Ch_ID, 1B Prod, 1B Cons]  (4B)
   Op_Boot_Cell       : constant Byte := 1;
   Op_Begin_Restart   : constant Byte := 2;
   Op_Complete_Reload : constant Byte := 3;
   Op_Connect_Bus     : constant Byte := 4;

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

end NakedHyper_Control;
