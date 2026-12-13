with Interfaces;       use Interfaces;
with NakedHyper_Types; use NakedHyper_Types;
with NakedHyper_S2MMU; use NakedHyper_S2MMU;

package NakedHyper_HW is

   --  Guest -> Hypervisor Hypercall ABI (x0..x2 on ARM64 HVC, rdi/rsi/rdx on x86 VMMCALL)
   HC_Heartbeat_Poll : constant Unsigned_64 := 1;
   HC_Bus_Send       : constant Unsigned_64 := 2;
   HC_Bus_Recv       : constant Unsigned_64 := 3;

   Action_Continue          : constant Unsigned_64 := 0;
   Action_Inject_Rogue_Read : constant Unsigned_64 := 16#BAD0_ACC5#;

   type Guest_Exit_Kind is
     (Exit_Hypercall,
      Exit_Stage2_Violation,
      Exit_Unexpected_Trap);

   type Guest_Exit_Info is record
      Kind      : Guest_Exit_Kind := Exit_Unexpected_Trap;
      Arg0      : Unsigned_64     := 0;
      Arg1      : Unsigned_64     := 0;
      Arg2      : Unsigned_64     := 0;
      Fault_GPA : Unsigned_64     := 0;
      Syndrome  : Unsigned_64     := 0;
   end record;

   type AP_Worker_Proc is access procedure (Core : Guest_Core_ID);

   function Current_Target_Arch return Target_Arch;

   procedure HW_Register_AP_Worker (Worker : AP_Worker_Proc);

   procedure HW_Init_Platform
     (Online_Cores   : out Positive;
      Virt_Supported : out Boolean);

   procedure Serial_Put (S : String);
   procedure Serial_Put_Line (S : String);
   procedure Serial_Try_Get_Char (Ch : out Character; Got : out Boolean);

   procedure HW_Spin_Lock;
   procedure HW_Spin_Unlock;
   procedure HW_Pause;

   procedure HW_Install_Cell_S2_Table
     (Cell  : Cell_ID;
      Table : S2_L2_Table);

   procedure HW_Scrub_And_Load_Cell_Payload
     (Cell             : Cell_ID;
      Code_Frame       : Allocatable_Frame_Index;
      Data_Frame       : Allocatable_Frame_Index;
      Use_V2_Payload   : Boolean;
      Preserve_Arena   : Boolean;
      Entry_PA_Out     : out Unsigned_64;
      Payload_SHA_Out  : out Bytes_32);

   procedure HW_Get_Default_Payload_Hash
     (Use_V2_Payload  : Boolean;
      Payload_SHA_Out : out Bytes_32);

   procedure HW_Run_Guest_Step
     (Cell      : Cell_ID;
      Ret_Val0  : Unsigned_64;
      Ret_Val1  : Unsigned_64;
      Exit_Info : out Guest_Exit_Info);

   procedure HW_Poweroff
     with No_Return;

end NakedHyper_HW;
