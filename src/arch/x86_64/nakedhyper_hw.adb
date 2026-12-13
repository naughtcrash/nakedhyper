with System;
with System.Storage_Elements; use System.Storage_Elements;
with NakedCore;
with NakedCore.Boot;
with NakedCore.CPU;
with NakedCore.Drivers.Serial;
with NakedHyper_Crypto;       use NakedHyper_Crypto;

package body NakedHyper_HW is

   Global_Lock_Byte  : aliased NakedCore.Byte := 0 with Alignment => 64;
   Registered_Worker : AP_Worker_Proc := null;
   Core_SVM_Ready    : array (0 .. 15) of Boolean := (others => False);

   --  4 KiB-aligned AMD-V Structures per Core / per Cell
   type Page_4K_Bytes is array (0 .. 4095) of Unsigned_8 with Alignment => 4096;
   type Page_512_U64  is array (0 .. 511)  of Unsigned_64 with Alignment => 4096;
   type Guest_GPR_Arr is array (0 .. 15)   of Unsigned_64 with Alignment => 64;

   Host_Save_Area : array (0 .. 15) of aliased Page_4K_Bytes := (others => (others => 0));
   Cell_VMCB      : array (Cell_ID) of aliased Page_4K_Bytes := (others => (others => 0));
   Cell_NPT_PML4  : array (Cell_ID) of aliased Page_512_U64  := (others => (others => 0));
   Cell_NPT_PDPT  : array (Cell_ID) of aliased Page_512_U64  := (others => (others => 0));
   Cell_NPT_PD    : array (Cell_ID) of aliased Page_512_U64  := (others => (others => 0));
   Cell_GPRs      : array (Cell_ID) of aliased Guest_GPR_Arr := (others => (others => 0));

   function nh_x86_has_svm_npt return Unsigned_64
     with Import, Convention => C, External_Name => "nh_x86_has_svm_npt";

   procedure nh_x86_svm_enable_core (Hsave_PA : Unsigned_64)
     with Import, Convention => C, External_Name => "nh_x86_svm_enable_core";

   procedure nh_x86_svm_vmrun (VMCB_PA : Unsigned_64; GPRs_Addr : System.Address)
     with Import, Convention => C, External_Name => "nh_x86_svm_vmrun";

   Guest_V1_Start : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_x86_v1_start";
   Guest_V1_End   : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_x86_v1_end";
   Guest_V2_Start : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_x86_v2_start";
   Guest_V2_End   : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_x86_v2_end";

   procedure Write_VMCB_U8 (C : Cell_ID; Off : Natural; V : Unsigned_8) is
   begin
      Cell_VMCB (C) (Off) := V;
   end Write_VMCB_U8;

   procedure Write_VMCB_U16 (C : Cell_ID; Off : Natural; V : Unsigned_16) is
      R : Unsigned_16
        with Address => Cell_VMCB (C) (Off)'Address, Import, Volatile;
   begin
      R := V;
   end Write_VMCB_U16;

   procedure Write_VMCB_U32 (C : Cell_ID; Off : Natural; V : Unsigned_32) is
      R : Unsigned_32
        with Address => Cell_VMCB (C) (Off)'Address, Import, Volatile;
   begin
      R := V;
   end Write_VMCB_U32;

   procedure Write_VMCB_U64 (C : Cell_ID; Off : Natural; V : Unsigned_64) is
      R : Unsigned_64
        with Address => Cell_VMCB (C) (Off)'Address, Import, Volatile;
   begin
      R := V;
   end Write_VMCB_U64;

   function Read_VMCB_U64 (C : Cell_ID; Off : Natural) return Unsigned_64 is
      R : Unsigned_64
        with Address => Cell_VMCB (C) (Off)'Address, Import, Volatile;
   begin
      return R;
   end Read_VMCB_U64;

   procedure Set_VMCB_Segment
     (C        : Cell_ID;
      Off      : Natural;
      Selector : Unsigned_16;
      Attrib   : Unsigned_16;
      Limit    : Unsigned_32;
      Base     : Unsigned_64)
   is
   begin
      Write_VMCB_U16 (C, Off + 0, Selector);
      Write_VMCB_U16 (C, Off + 2, Attrib);
      Write_VMCB_U32 (C, Off + 4, Limit);
      Write_VMCB_U64 (C, Off + 8, Base);
   end Set_VMCB_Segment;

   procedure NakedCore_AP_Bridge (Core : NakedCore.Core_ID) is
      C : constant Natural := Natural (Core);
   begin
      if C in 1 .. 15 then
         if not Core_SVM_Ready (C) then
            nh_x86_svm_enable_core
              (Unsigned_64 (To_Integer (Host_Save_Area (C)'Address)));
            Core_SVM_Ready (C) := True;
         end if;
         if Registered_Worker /= null then
            Registered_Worker (Guest_Core_ID (C));
         end if;
      end if;
   end NakedCore_AP_Bridge;

   function Current_Target_Arch return Target_Arch is
   begin
      return Arch_X86_64_SVM;
   end Current_Target_Arch;

   procedure HW_Register_AP_Worker (Worker : AP_Worker_Proc) is
   begin
      Registered_Worker := Worker;
      NakedCore.CPU.Register_Worker (NakedCore_AP_Bridge'Access);
   end HW_Register_AP_Worker;

   procedure HW_Init_Platform
     (Online_Cores   : out Positive;
      Virt_Supported : out Boolean)
   is
      Online_NC : NakedCore.Core_Count := 1;
   begin
      NakedCore.Boot.Initialize (Emit_Banner => False);
      Virt_Supported := (nh_x86_has_svm_npt = 1);
      if Virt_Supported then
         nh_x86_svm_enable_core
           (Unsigned_64 (To_Integer (Host_Save_Area (0)'Address)));
         Core_SVM_Ready (0) := True;
      end if;
      NakedCore.CPU.Initialize_Multicore
        (Max_Cores    => 4,
         Online_Cores => Online_NC);
      Online_Cores := Positive (Online_NC);
   end HW_Init_Platform;

   procedure Serial_Put (S : String) is
   begin
      NakedCore.Drivers.Serial.Put_String (S);
   end Serial_Put;

   procedure Serial_Put_Line (S : String) is
   begin
      NakedCore.Drivers.Serial.Put_Line (S);
   end Serial_Put_Line;

   procedure Serial_Try_Get_Char (Ch : out Character; Got : out Boolean) is
      B : NakedCore.Byte;
   begin
      NakedCore.Drivers.Serial.Try_Read_Byte (B, Got);
      if Got then
         Ch := Character'Val (Natural (B));
      else
         Ch := ASCII.NUL;
      end if;
   end Serial_Try_Get_Char;

   procedure HW_Spin_Lock is
   begin
      NakedCore.CPU.Spin_Lock (Global_Lock_Byte'Address);
   end HW_Spin_Lock;

   procedure HW_Spin_Unlock is
   begin
      NakedCore.CPU.Spin_Unlock (Global_Lock_Byte'Address);
   end HW_Spin_Unlock;

   procedure HW_Pause is
   begin
      NakedCore.CPU.Pause;
   end HW_Pause;

   procedure HW_Install_Cell_S2_Table
     (Cell  : Cell_ID;
      Table : S2_L2_Table)
   is
      PDPT_PA : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (Cell_NPT_PDPT (Cell)'Address));
      PD_PA   : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (Cell_NPT_PD (Cell)'Address));
   begin
      Cell_NPT_PML4 (Cell) := (others => 0);
      Cell_NPT_PDPT (Cell) := (others => 0);
      Cell_NPT_PD   (Cell) := (others => 0);

      for F in Frame_Index loop
         Cell_NPT_PD (Cell) (F) := Table (F);
      end loop;

      --  NPT upper-level directory pointers require Present | RW | User (0x07)
      Cell_NPT_PDPT (Cell) (0) := PD_PA   or 16#07#;
      Cell_NPT_PML4 (Cell) (0) := PDPT_PA or 16#07#;

      Write_VMCB_U64
        (Cell, 16#0B0#,
         Unsigned_64 (To_Integer (Cell_NPT_PML4 (Cell)'Address)));
      NakedCore.CPU.Full_Memory_Barrier;
   end HW_Install_Cell_S2_Table;

   procedure Copy_And_Hash_Payload
     (Use_V2  : Boolean;
      Dest_PA : Unsigned_64;
      Copy_It : Boolean;
      Sha_Out : out Bytes_32)
   is
      S_Addr : constant Integer_Address :=
        (if Use_V2 then To_Integer (Guest_V2_Start'Address)
         else To_Integer (Guest_V1_Start'Address));
      E_Addr : constant Integer_Address :=
        (if Use_V2 then To_Integer (Guest_V2_End'Address)
         else To_Integer (Guest_V1_End'Address));
      Len    : constant Positive := Positive (E_Addr - S_Addr);
      Src    : Byte_Array (1 .. Len) with Address => To_Address (S_Addr), Import;
   begin
      Compute_SHA256 (Src, Sha_Out);
      if Copy_It then
         declare
            Dst : Byte_Array (1 .. Len)
              with Address => To_Address (Integer_Address (Dest_PA)), Import;
         begin
            for I in 1 .. Len loop
               Dst (I) := Src (I);
            end loop;
         end;
      end if;
   end Copy_And_Hash_Payload;

   procedure HW_Get_Default_Payload_Hash
     (Use_V2_Payload  : Boolean;
      Payload_SHA_Out : out Bytes_32)
   is
   begin
      Copy_And_Hash_Payload (Use_V2_Payload, 0, False, Payload_SHA_Out);
   end HW_Get_Default_Payload_Hash;

   procedure Scrub_Phys_Range (Start_PA : Unsigned_64; Bytes : Unsigned_64) is
      Words : constant Natural := Natural (Bytes / 8);
      type U64_Arr is array (1 .. Words) of Unsigned_64;
      Mem   : U64_Arr with Address => To_Address (Integer_Address (Start_PA)), Import;
   begin
      for I in Mem'Range loop
         Mem (I) := 0;
      end loop;
   end Scrub_Phys_Range;

   procedure Build_Guest_Long_Mode_Identity_PT (Data_PA : Unsigned_64) is
      G_PML4_PA : constant Unsigned_64 := Data_PA + 16#001F_C000#;
      G_PDPT_PA : constant Unsigned_64 := Data_PA + 16#001F_D000#;
      G_PD_PA   : constant Unsigned_64 := Data_PA + 16#001F_E000#;
      G_PML4    : Page_512_U64 with Address => To_Address (Integer_Address (G_PML4_PA)), Import;
      G_PDPT    : Page_512_U64 with Address => To_Address (Integer_Address (G_PDPT_PA)), Import;
      G_PD      : Page_512_U64 with Address => To_Address (Integer_Address (G_PD_PA)),   Import;
   begin
      G_PML4 := (others => 0);
      G_PDPT := (others => 0);
      G_PD   := (others => 0);

      G_PML4 (0) := G_PDPT_PA or 16#07#;
      G_PDPT (0) := G_PD_PA   or 16#07#;
      --  Guest Stage-1 maps 0..512 MiB GVA == GPA; real isolation is enforced
      --  by Hardware Nested Page Table (N_CR3) built by SPARK NakedHyper_S2MMU!
      for I in 0 .. 255 loop
         G_PD (I) := (Unsigned_64 (I) * 16#0020_0000#) or 16#87#;
      end loop;
   end Build_Guest_Long_Mode_Identity_PT;

   procedure HW_Scrub_And_Load_Cell_Payload
     (Cell             : Cell_ID;
      Code_Frame       : Allocatable_Frame_Index;
      Data_Frame       : Allocatable_Frame_Index;
      Use_V2_Payload   : Boolean;
      Preserve_Arena   : Boolean;
      Entry_PA_Out     : out Unsigned_64;
      Payload_SHA_Out  : out Bytes_32)
   is
      Code_PA     : constant Unsigned_64 := Frame_To_Phys_Addr (Code_Frame);
      Data_PA     : constant Unsigned_64 := Frame_To_Phys_Addr (Data_Frame);
      Rogue_PA    : constant Unsigned_64 := Frame_To_Phys_Addr (10); --  Cell 2 Code PA
      Saved_NCR3  : constant Unsigned_64 := Read_VMCB_U64 (Cell, 16#0B0#);
   begin
      Scrub_Phys_Range (Code_PA, 65_536);
      if not Preserve_Arena then
         Scrub_Phys_Range (Data_PA, 65_536);
      else
         Scrub_Phys_Range (Data_PA + 4096, 61_440);
      end if;

      Build_Guest_Long_Mode_Identity_PT (Data_PA);
      Copy_And_Hash_Payload (Use_V2_Payload, Code_PA, True, Payload_SHA_Out);

      --  Initialize 4 KiB AMD-V VMCB
      Cell_VMCB (Cell) := (others => 0);

      --  Control Area: intercept HLT/SHUTDOWN, VMRUN + VMMCALL, enable NPT!
      Write_VMCB_U32 (Cell, 16#00C#, 16#8100_0000#); --  HLT(24) | SHUTDOWN(31)
      Write_VMCB_U32 (Cell, 16#010#, 16#0000_0003#); --  VMRUN(0) | VMMCALL(1)
      Write_VMCB_U32 (Cell, 16#058#, Unsigned_32 (Cell)); --  ASID = Cell (>= 1)
      Write_VMCB_U8  (Cell, 16#05C#, 1);             --  TLB_CONTROL = flush ASID
      Write_VMCB_U64 (Cell, 16#060#, 16#0000_0000_0100_0000#); --  V_INTR_MASKING
      Write_VMCB_U64 (Cell, 16#090#, 1);             --  NP_ENABLE = 1 (Hardware NPT!)
      Write_VMCB_U64 (Cell, 16#0B0#, Saved_NCR3);

      --  State Save Area (+0x400): 64-bit Long Mode Ring-0 Guest Cell
      --  Exact AMD64 APM Vol. 2 Table B-2 VMCB State-Save Offsets:
      Set_VMCB_Segment (Cell, 16#400#, 16#0010#, 16#0C93#, 16#FFFF_FFFF#, 0); --  ES
      Set_VMCB_Segment (Cell, 16#410#, 16#0008#, 16#0A9B#, 16#FFFF_FFFF#, 0); --  CS (L=1)
      Set_VMCB_Segment (Cell, 16#420#, 16#0010#, 16#0C93#, 16#FFFF_FFFF#, 0); --  SS
      Set_VMCB_Segment (Cell, 16#430#, 16#0010#, 16#0C93#, 16#FFFF_FFFF#, 0); --  DS
      Write_VMCB_U8  (Cell, 16#4CB#, 0);                      --  CPL = 0
      Write_VMCB_U64 (Cell, 16#4D0#, 16#0000_0000_0000_1D00#); --  EFER: SVME|NXE|LMA|LME
      Write_VMCB_U64 (Cell, 16#548#, 16#0000_0000_0000_0020#); --  CR4: PAE
      Write_VMCB_U64 (Cell, 16#550#, Data_PA + 16#001F_C000#); --  gCR3
      Write_VMCB_U64 (Cell, 16#558#, 16#0000_0000_8001_0031#); --  CR0: PG|WP|NE|ET|PE
      Write_VMCB_U64 (Cell, 16#560#, 16#0000_0000_0000_0400#); --  DR7
      Write_VMCB_U64 (Cell, 16#568#, 16#0000_0000_FFFF_0FF0#); --  DR6
      Write_VMCB_U64 (Cell, 16#570#, 16#0000_0000_0000_0002#); --  RFLAGS
      Write_VMCB_U64 (Cell, 16#578#, Code_PA);                 --  RIP
      Write_VMCB_U64 (Cell, 16#5D8#, Data_PA + 16#001F_B000#); --  RSP
      Write_VMCB_U64 (Cell, 16#668#, 16#0007_0406_0007_0406#); --  G_PAT (WB)

      Cell_GPRs (Cell) := (others => 0);
      Cell_GPRs (Cell) (10) := Unsigned_64 (Cell); --  %r12 = Cell_ID
      Cell_GPRs (Cell) (11) := Data_PA;            --  %r13 = Persistent Arena GPA
      Cell_GPRs (Cell) (12) := Rogue_PA;           --  %r14 = Rogue Cross-Cell GPA

      Entry_PA_Out := Code_PA;
   end HW_Scrub_And_Load_Cell_Payload;

   procedure HW_Run_Guest_Step
     (Cell      : Cell_ID;
      Ret_Val0  : Unsigned_64;
      Ret_Val1  : Unsigned_64;
      Exit_Info : out Guest_Exit_Info)
   is
      VMCB_PA   : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (Cell_VMCB (Cell)'Address));
      Exit_Code : Unsigned_64;
      Exit_Inf2 : Unsigned_64;
      Cur_RIP   : Unsigned_64;
   begin
      Write_VMCB_U64 (Cell, 16#5F8#, Ret_Val0); --  Guest %rax
      Cell_GPRs (Cell) (0) := Ret_Val1;         --  Guest %rbx

      nh_x86_svm_vmrun (VMCB_PA, Cell_GPRs (Cell)'Address);

      Exit_Code := Read_VMCB_U64 (Cell, 16#070#);
      Exit_Inf2 := Read_VMCB_U64 (Cell, 16#080#);

      if Exit_Code = 16#0081# then
         --  VMEXIT_VMMCALL (3-byte instruction 0F 01 D9; RIP is at 0x578!)
         Cur_RIP := Read_VMCB_U64 (Cell, 16#578#);
         Write_VMCB_U64 (Cell, 16#578#, Cur_RIP + 3);
         Exit_Info :=
           (Kind      => Exit_Hypercall,
            Arg0      => Cell_GPRs (Cell) (4), --  %rdi
            Arg1      => Cell_GPRs (Cell) (3), --  %rsi
            Arg2      => Cell_GPRs (Cell) (2), --  %rdx
            Fault_GPA => 0,
            Syndrome  => Exit_Code);
      elsif Exit_Code = 16#0400# then
         --  VMEXIT_NPF: Hardware Nested Page Table Fault!
         Exit_Info :=
           (Kind      => Exit_Stage2_Violation,
            Arg0      => 0,
            Arg1      => 0,
            Arg2      => 0,
            Fault_GPA => Exit_Inf2,
            Syndrome  => Exit_Code);
      else
         Exit_Info :=
           (Kind      => Exit_Unexpected_Trap,
            Arg0      => 0,
            Arg1      => 0,
            Arg2      => 0,
            Fault_GPA => Exit_Inf2,
            Syndrome  => Exit_Code);
      end if;
   end HW_Run_Guest_Step;

   procedure HW_Poweroff is
   begin
      NakedCore.Boot.Shutdown (Success => True);
   end HW_Poweroff;

end NakedHyper_HW;
