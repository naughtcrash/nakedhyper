with System;
with System.Machine_Code;     use System.Machine_Code;
with System.Storage_Elements; use System.Storage_Elements;
with NakedHyper_Crypto;       use NakedHyper_Crypto;

package body NakedHyper_HW is

   PL011_DR : constant Integer_Address := 16#0900_0000#;
   PL011_FR : constant Integer_Address := 16#0900_0018#;
   PL011_CR : constant Integer_Address := 16#0900_0030#;

   PSCI_CPU_ON_64  : constant Unsigned_64 := 16#C400_0003#;
   PSCI_SYSTEM_OFF : constant Unsigned_64 := 16#8400_0008#;

   Global_Lock : aliased Unsigned_32 := 0 with Alignment => 64;
   Registered_Worker : AP_Worker_Proc := null;

   AP_Online_Flags : array (1 .. 3) of aliased Unsigned_64 := (others => 0);
   pragma Volatile_Components (AP_Online_Flags);

   --  Stage-2 Page Tables (4 KiB aligned in EL2 .bss)
   type Page_512_U64 is array (0 .. 511) of Unsigned_64 with Alignment => 4096;
   Cell_S2_L1 : array (Cell_ID) of aliased Page_512_U64 := (others => (others => 0));
   Cell_S2_L2 : array (Cell_ID) of aliased Page_512_U64 := (others => (others => 0));

   --  Per-Cell EL2 <-> EL1h World-Switch Context (39 x 64-bit slots)
   type ARM64_Guest_Ctx is array (0 .. 38) of Unsigned_64 with Alignment => 64;
   Cell_Ctx : array (Cell_ID) of aliased ARM64_Guest_Ctx := (others => (others => 0));

   --  Assembly imports from el2_boot.S & guest_cells_arm64.S
   function nh_arm64_current_el return Unsigned_64
     with Import, Convention => C, External_Name => "nh_arm64_current_el";

   function nh_arm64_smc
     (Fn, Arg0, Arg1, Arg2 : Unsigned_64) return Unsigned_64
     with Import, Convention => C, External_Name => "nh_arm64_smc";

   procedure nh_arm64_icache_sync
     with Import, Convention => C, External_Name => "nh_arm64_icache_sync";

   procedure nh_arm64_spin_lock (Lock_Addr : System.Address)
     with Import, Convention => C, External_Name => "nh_arm64_spin_lock";

   procedure nh_arm64_spin_unlock (Lock_Addr : System.Address)
     with Import, Convention => C, External_Name => "nh_arm64_spin_unlock";

   function nh_arm64_atomic_load_64 (Addr : System.Address) return Unsigned_64
     with Import, Convention => C, External_Name => "nh_arm64_atomic_load_64";

   procedure nh_arm64_atomic_store_64 (Addr : System.Address; Val : Unsigned_64)
     with Import, Convention => C, External_Name => "nh_arm64_atomic_store_64";

   procedure nh_el2_run_guest (Ctx_Addr : System.Address)
     with Import, Convention => C, External_Name => "nh_el2_run_guest";

   EL2_AP_Entry_Sym : Unsigned_8
     with Import, Convention => C, External_Name => "_el2_ap_entry";

   Guest_V1_Start : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_arm64_v1_start";
   Guest_V1_End   : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_arm64_v1_end";
   Guest_V2_Start : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_arm64_v2_start";
   Guest_V2_End   : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_arm64_v2_end";

   procedure AP_Entry_C (Core_U64 : Unsigned_64)
     with Export, Convention => C, External_Name => "nh_aarch64_ap_entry";

   procedure AP_Entry_C (Core_U64 : Unsigned_64) is
      C : constant Natural := Natural (Core_U64);
   begin
      if C in 1 .. 3 then
         nh_arm64_atomic_store_64 (AP_Online_Flags (C)'Address, 1);
         if Registered_Worker /= null then
            Registered_Worker (Guest_Core_ID (C));
         end if;
      end if;
      loop
         Asm ("wfi", Volatile => True);
      end loop;
   end AP_Entry_C;

   function Read_Reg32 (Addr : Integer_Address) return Unsigned_32 is
      R : Unsigned_32 with Address => To_Address (Addr), Import, Volatile;
   begin
      return R;
   end Read_Reg32;

   procedure Write_Reg32 (Addr : Integer_Address; Val : Unsigned_32) is
      R : Unsigned_32 with Address => To_Address (Addr), Import, Volatile;
   begin
      R := Val;
   end Write_Reg32;

   function Current_Target_Arch return Target_Arch is
   begin
      return Arch_ARM64_EL2;
   end Current_Target_Arch;

   procedure HW_Register_AP_Worker (Worker : AP_Worker_Proc) is
   begin
      Registered_Worker := Worker;
   end HW_Register_AP_Worker;

   function Read_CNTPCT return Unsigned_64 is
      V : Unsigned_64;
   begin
      Asm ("mrs %0, cntpct_el0",
           Outputs  => Unsigned_64'Asm_Output ("=r", V),
           Volatile => True);
      return V;
   end Read_CNTPCT;

   function Read_CNTFRQ return Unsigned_64 is
      V : Unsigned_64;
   begin
      Asm ("mrs %0, cntfrq_el0",
           Outputs  => Unsigned_64'Asm_Output ("=r", V),
           Volatile => True);
      if V < 1_000 then
         return 62_500_000;
      end if;
      return V;
   end Read_CNTFRQ;

   procedure HW_Init_Platform
     (Online_Cores   : out Positive;
      Virt_Supported : out Boolean)
   is
      EL_Now   : constant Unsigned_64 := nh_arm64_current_el;
      AP_Entry : constant Unsigned_64 := Unsigned_64 (To_Integer (EL2_AP_Entry_Sym'Address));
      Wait_Ticks : constant Unsigned_64 := Read_CNTFRQ / 2; --  500 ms deadline
      Count    : Positive := 1;
      Rc       : Unsigned_64 with Unreferenced;
   begin
      Write_Reg32 (PL011_CR, 16#0301#); --  Enable UARTEN | TXE | RXE
      Virt_Supported := (EL_Now = 2);

      if Virt_Supported then
         for Target in 1 .. 3 loop
            Rc := nh_arm64_smc
              (PSCI_CPU_ON_64,
               Unsigned_64 (Target),
               AP_Entry,
               Unsigned_64 (Target));
            declare
               Deadline : constant Unsigned_64 := Read_CNTPCT + Wait_Ticks;
            begin
               while nh_arm64_atomic_load_64 (AP_Online_Flags (Target)'Address) = 0
                 and then Read_CNTPCT < Deadline
               loop
                  Asm ("yield", Volatile => True);
               end loop;
            end;
            if nh_arm64_atomic_load_64 (AP_Online_Flags (Target)'Address) /= 0 then
               Count := Count + 1;
            end if;
         end loop;
      end if;

      Online_Cores := Count;
   end HW_Init_Platform;

   procedure Serial_Put_Char (C : Character) is
   begin
      for Spin in 1 .. 200_000 loop
         exit when (Read_Reg32 (PL011_FR) and 16#20#) = 0;
      end loop;
      Write_Reg32 (PL011_DR, Unsigned_32 (Character'Pos (C)));
   end Serial_Put_Char;

   procedure Serial_Put (S : String) is
   begin
      for I in S'Range loop
         Serial_Put_Char (S (I));
      end loop;
   end Serial_Put;

   procedure Serial_Put_Line (S : String) is
   begin
      Serial_Put (S);
      Serial_Put_Char (ASCII.CR);
      Serial_Put_Char (ASCII.LF);
   end Serial_Put_Line;

   procedure Serial_Try_Get_Char (Ch : out Character; Got : out Boolean) is
   begin
      if (Read_Reg32 (PL011_FR) and 16#10#) = 0 then
         Ch  := Character'Val (Natural (Read_Reg32 (PL011_DR) and 16#FF#));
         Got := True;
      else
         Ch  := ASCII.NUL;
         Got := False;
      end if;
   end Serial_Try_Get_Char;

   procedure HW_Spin_Lock is
   begin
      nh_arm64_spin_lock (Global_Lock'Address);
   end HW_Spin_Lock;

   procedure HW_Spin_Unlock is
   begin
      nh_arm64_spin_unlock (Global_Lock'Address);
   end HW_Spin_Unlock;

   procedure HW_Pause is
   begin
      Asm ("yield", Volatile => True);
   end HW_Pause;

   procedure HW_Install_Cell_S2_Table
     (Cell  : Cell_ID;
      Table : S2_L2_Table)
   is
      L2_PA : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (Cell_S2_L2 (Cell)'Address));
      L1_PA : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (Cell_S2_L1 (Cell)'Address));
   begin
      Cell_S2_L1 (Cell) := (others => 0);
      Cell_S2_L2 (Cell) := (others => 0);

      for F in Frame_Index loop
         Cell_S2_L2 (Cell) (F) := Table (F);
      end loop;

      --  L1[1] covers 0x4000_0000 .. 0x7FFF_FFFF (DRAM window)
      Cell_S2_L1 (Cell) (1) := L2_PA or 16#0000_0000_0000_0003#;

      --  VTTBR_EL2: [63:48] VMID = Cell, [47:0] Stage-2 L1 base PA
      Cell_Ctx (Cell) (34) := Shift_Left (Unsigned_64 (Cell), 48) or L1_PA;
      Asm ("dsb ish", Volatile => True);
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
         nh_arm64_icache_sync;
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

   procedure HW_Scrub_And_Load_Cell_Payload
     (Cell             : Cell_ID;
      Code_Frame       : Allocatable_Frame_Index;
      Data_Frame       : Allocatable_Frame_Index;
      Use_V2_Payload   : Boolean;
      Preserve_Arena   : Boolean;
      Entry_PA_Out     : out Unsigned_64;
      Payload_SHA_Out  : out Bytes_32)
   is
      Code_PA      : constant Unsigned_64 := Frame_To_ARM64_PA (Code_Frame);
      Data_PA      : constant Unsigned_64 := Frame_To_ARM64_PA (Data_Frame);
      Rogue_PA     : constant Unsigned_64 := Frame_To_ARM64_PA (10); --  Cell 2 Code PA
      Saved_VTTBR  : constant Unsigned_64 := Cell_Ctx (Cell) (34);
   begin
      --  Scrub 64 KiB active code window (and full 2 MiB on cold boot)
      Scrub_Phys_Range (Code_PA, 65_536);
      if not Preserve_Arena then
         Scrub_Phys_Range (Data_PA, 65_536);
      else
         --  Preserve first 4 KiB Persistent Arena page; scrub scratch/stack above it!
         Scrub_Phys_Range (Data_PA + 4096, 61_440);
      end if;

      Copy_And_Hash_Payload (Use_V2_Payload, Code_PA, True, Payload_SHA_Out);

      Cell_Ctx (Cell) := (others => 0);
      Cell_Ctx (Cell) (19) := Unsigned_64 (Cell); --  x19 = Cell_ID
      Cell_Ctx (Cell) (20) := Data_PA;            --  x20 = Persistent Arena GPA
      Cell_Ctx (Cell) (21) := Rogue_PA;           --  x21 = Cross-Cell Rogue Target GPA
      Cell_Ctx (Cell) (31) := Data_PA + 65_536;   --  SP_EL1
      Cell_Ctx (Cell) (32) := Code_PA;            --  ELR_EL2 (Guest PC)
      Cell_Ctx (Cell) (33) := 16#0000_03C5#;      --  SPSR_EL2 = EL1h, DAIF masked
      Cell_Ctx (Cell) (34) := Saved_VTTBR;

      Entry_PA_Out := Code_PA;
   end HW_Scrub_And_Load_Cell_Payload;

   procedure HW_Run_Guest_Step
     (Cell      : Cell_ID;
      Ret_Val0  : Unsigned_64;
      Ret_Val1  : Unsigned_64;
      Exit_Info : out Guest_Exit_Info)
   is
      ESR   : Unsigned_64;
      EC    : Unsigned_64;
      FAR   : Unsigned_64;
      HPFAR : Unsigned_64;
   begin
      Cell_Ctx (Cell) (0) := Ret_Val0;
      Cell_Ctx (Cell) (1) := Ret_Val1;

      nh_el2_run_guest (Cell_Ctx (Cell)'Address);

      ESR   := Cell_Ctx (Cell) (35);
      FAR   := Cell_Ctx (Cell) (36);
      HPFAR := Cell_Ctx (Cell) (37);
      EC    := Shift_Right (ESR, 26) and 16#3F#;

      if EC = 16#16# then
         --  HVC #0 from 64-bit EL1 Guest
         Exit_Info :=
           (Kind      => Exit_Hypercall,
            Arg0      => Cell_Ctx (Cell) (0),
            Arg1      => Cell_Ctx (Cell) (1),
            Arg2      => Cell_Ctx (Cell) (2),
            Fault_GPA => 0,
            Syndrome  => ESR);
      elsif EC = 16#24# or else EC = 16#20# then
         --  Stage-2 Data Abort (0x24) or Instruction Abort (0x20) from Lower EL!
         Exit_Info :=
           (Kind      => Exit_Stage2_Violation,
            Arg0      => 0,
            Arg1      => 0,
            Arg2      => 0,
            Fault_GPA => Shift_Left (HPFAR and 16#0000_FFFF_FFFF_FFF0#, 8)
                         or (FAR and 16#0FFF#),
            Syndrome  => ESR);
      else
         Exit_Info :=
           (Kind      => Exit_Unexpected_Trap,
            Arg0      => 0,
            Arg1      => 0,
            Arg2      => 0,
            Fault_GPA => FAR,
            Syndrome  => ESR);
      end if;
   end HW_Run_Guest_Step;

   procedure HW_Poweroff is
      Rc : Unsigned_64;
   begin
      Rc := nh_arm64_smc (PSCI_SYSTEM_OFF, 0, 0, 0);
      pragma Unreferenced (Rc);
      loop
         Asm ("wfi", Volatile => True);
      end loop;
   end HW_Poweroff;

end NakedHyper_HW;
