pragma SPARK_Mode (On);

package body NakedHyper_Arch_Spec is

   procedure Compute_Cell_Scrub_Plan
     (P              : Partition_Table;
      Cell           : Cell_ID;
      Code_Frame     : Allocatable_Frame_Index;
      Data_Frame     : Allocatable_Frame_Index;
      Preserve_Arena : Boolean;
      Arena_Valid    : Boolean;
      Plan_Out       : out Cell_Scrub_Plan;
      Status         : out Status_Code)
   is
      Keep : constant Boolean := (Preserve_Arena and then Arena_Valid);
   begin
      Plan_Out := (Code_Frame         => 8,
                   Code_Start_Page_4K => 0,
                   Code_Page_Count_4K => Pages_4K_Per_Frame,
                   Data_Frame         => 9,
                   Data_Start_Page_4K => 0,
                   Data_Page_Count_4K => Pages_4K_Per_Frame,
                   Preserving_Arena   => False);

      if Code_Frame = Data_Frame
        or else not Cell_Owns_Frame (P, Cell, Code_Frame)
        or else P.Frames (Code_Frame).Perm /= Perm_RX
        or else P.Frames (Code_Frame).Is_Arena
        or else not Cell_Owns_Frame (P, Cell, Data_Frame)
        or else P.Frames (Data_Frame).Perm /= Perm_RW
        or else not P.Frames (Data_Frame).Is_Arena
      then
         Status := Status_Permission_Denied;
         return;
      end if;

      Plan_Out :=
        (Code_Frame         => Code_Frame,
         Code_Start_Page_4K => 0,
         Code_Page_Count_4K => Pages_4K_Per_Frame,
         Data_Frame         => Data_Frame,
         Data_Start_Page_4K => (if Keep then Arena_Preserved_Pages_4K else 0),
         Data_Page_Count_4K =>
           (if Keep then Pages_4K_Per_Frame - Arena_Preserved_Pages_4K
            else Pages_4K_Per_Frame),
         Preserving_Arena   => Keep);
      Status := Status_OK;
   end Compute_Cell_Scrub_Plan;

   function Encode_ARM64_VTTBR
     (Cell  : Cell_ID;
      L1_PA : Unsigned_64) return Unsigned_64
   is
   begin
      return Shift_Left (Unsigned_64 (Cell), 48) or L1_PA;
   end Encode_ARM64_VTTBR;

   procedure Build_ARM64_S2_Hierarchy
     (Table  : S2_L2_Table;
      L2_PA  : Unsigned_64;
      L1_Out : out Page_512_U64;
      L2_Out : out Page_512_U64)
   is
   begin
      L1_Out := (others => 0);
      L2_Out := (others => 0);

      for F in Frame_Index loop
         L2_Out (F) := Table (F);
         pragma Loop_Invariant
           (for all K in 0 .. F => L2_Out (K) = Table (K));
         pragma Loop_Invariant
           (for all K in Max_Frames .. Page_U64_Index'Last => L2_Out (K) = 0);
      end loop;

      --  L1[1] covers 0x4000_0000 .. 0x7FFF_FFFF (DRAM window)
      L1_Out (1) := L2_PA or 16#0000_0000_0000_0003#;
   end Build_ARM64_S2_Hierarchy;

   procedure Build_ARM64_Initial_Context
     (Cell               : Cell_ID;
      Code_Frame         : Allocatable_Frame_Index;
      Data_Frame         : Allocatable_Frame_Index;
      Rogue_Target_Frame : Allocatable_Frame_Index;
      Saved_VTTBR        : Unsigned_64;
      Ctx_Out            : out ARM64_Guest_Ctx;
      Entry_PA_Out       : out Unsigned_64)
   is
      Code_PA  : constant Unsigned_64 := Frame_To_ARM64_PA (Code_Frame);
      Data_PA  : constant Unsigned_64 := Frame_To_ARM64_PA (Data_Frame);
      Rogue_PA : constant Unsigned_64 := Frame_To_ARM64_PA (Rogue_Target_Frame);
   begin
      Ctx_Out      := (others => 0);
      Ctx_Out (19) := Unsigned_64 (Cell);
      Ctx_Out (20) := Data_PA;
      Ctx_Out (21) := Rogue_PA;
      Ctx_Out (31) := Data_PA + ARM64_Guest_Stack_Offset;
      Ctx_Out (32) := Code_PA;
      Ctx_Out (33) := ARM64_SPSR_EL1h_Masked;
      Ctx_Out (34) := Saved_VTTBR;
      Entry_PA_Out := Code_PA;
   end Build_ARM64_Initial_Context;

   procedure Build_ARM64_Initial_Ext_Context
     (Ext_Out : out ARM64_Ext_Guest_Ctx)
   is
   begin
      Ext_Out      := (others => 0);
      Ext_Out (67) := 16#0000_0000_30D0_0800#; --  SCTLR_EL1 (Stage-1 MMU off, RES1)
      Ext_Out (79) := 16#0000_0000_0030_0000#; --  CPACR_EL1 (FPEN = 0b11)
   end Build_ARM64_Initial_Ext_Context;

   procedure Prepare_ARM64_Guest_Step
     (Ctx      : in out ARM64_Guest_Ctx;
      Ret_Val0 : Unsigned_64;
      Ret_Val1 : Unsigned_64)
   is
   begin
      Ctx (0) := Ret_Val0;
      Ctx (1) := Ret_Val1;
   end Prepare_ARM64_Guest_Step;

   function Decode_ARM64_Guest_Exit
     (Ctx : ARM64_Guest_Ctx) return Guest_Exit_Info
   is
      ESR   : constant Unsigned_64 := Ctx (35);
      FAR   : constant Unsigned_64 := Ctx (36);
      HPFAR : constant Unsigned_64 := Ctx (37);
      EC    : constant Unsigned_64 := Shift_Right (ESR, 26) and 16#3F#;
   begin
      if EC = 16#16# then
         return
           (Kind      => Exit_Hypercall,
            Arg0      => Ctx (0),
            Arg1      => Ctx (1),
            Arg2      => Ctx (2),
            Fault_GPA => 0,
            Syndrome  => ESR);
      elsif EC = ARM64_EC_EL2_IRQ_Preempt then
         return
           (Kind      => Exit_Timer_Preempt,
            Arg0      => 0,
            Arg1      => 0,
            Arg2      => 0,
            Fault_GPA => 0,
            Syndrome  => ESR);
      elsif EC = 16#01# then
         return
           (Kind      => Exit_Guest_Halt_Yield,
            Arg0      => 0,
            Arg1      => 0,
            Arg2      => 0,
            Fault_GPA => 0,
            Syndrome  => ESR);
      elsif EC = 16#24# or else EC = 16#20# then
         return
           (Kind      => Exit_Stage2_Violation,
            Arg0      => 0,
            Arg1      => 0,
            Arg2      => 0,
            Fault_GPA => Shift_Left (HPFAR and 16#0000_FFFF_FFFF_FFF0#, 8)
                         or (FAR and 16#0FFF#),
            Syndrome  => ESR);
      else
         return
           (Kind      => Exit_Unexpected_Trap,
            Arg0      => 0,
            Arg1      => 0,
            Arg2      => 0,
            Fault_GPA => FAR,
            Syndrome  => ESR);
      end if;
   end Decode_ARM64_Guest_Exit;

   procedure VMCB_Write_U8
     (VMCB : in out Page_4K_Bytes;
      Off  : VMCB_Byte_Index;
      Val  : Byte)
   is
   begin
      VMCB (Off) := Val;
   end VMCB_Write_U8;

   procedure VMCB_Write_U16
     (VMCB : in out Page_4K_Bytes;
      Off  : Natural;
      Val  : Unsigned_16)
   is
   begin
      VMCB (Off + 0) := Byte (Val and 16#FF#);
      VMCB (Off + 1) := Byte (Shift_Right (Val, 8) and 16#FF#);
   end VMCB_Write_U16;

   procedure VMCB_Write_U32
     (VMCB : in out Page_4K_Bytes;
      Off  : Natural;
      Val  : Unsigned_32)
   is
   begin
      VMCB (Off + 0) := Byte (Val and 16#FF#);
      VMCB (Off + 1) := Byte (Shift_Right (Val, 8) and 16#FF#);
      VMCB (Off + 2) := Byte (Shift_Right (Val, 16) and 16#FF#);
      VMCB (Off + 3) := Byte (Shift_Right (Val, 24) and 16#FF#);
   end VMCB_Write_U32;

   procedure VMCB_Write_U64
     (VMCB : in out Page_4K_Bytes;
      Off  : Natural;
      Val  : Unsigned_64)
   is
   begin
      VMCB (Off + 0) := Byte (Val and 16#FF#);
      VMCB (Off + 1) := Byte (Shift_Right (Val, 8) and 16#FF#);
      VMCB (Off + 2) := Byte (Shift_Right (Val, 16) and 16#FF#);
      VMCB (Off + 3) := Byte (Shift_Right (Val, 24) and 16#FF#);
      VMCB (Off + 4) := Byte (Shift_Right (Val, 32) and 16#FF#);
      VMCB (Off + 5) := Byte (Shift_Right (Val, 40) and 16#FF#);
      VMCB (Off + 6) := Byte (Shift_Right (Val, 48) and 16#FF#);
      VMCB (Off + 7) := Byte (Shift_Right (Val, 56) and 16#FF#);
   end VMCB_Write_U64;

   procedure VMCB_Set_Segment
     (VMCB     : in out Page_4K_Bytes;
      Off      : Natural;
      Selector : Unsigned_16;
      Attrib   : Unsigned_16;
      Limit    : Unsigned_32;
      Base     : Unsigned_64)
   is
   begin
      VMCB_Write_U16 (VMCB, Off + 0, Selector);
      VMCB_Write_U16 (VMCB, Off + 2, Attrib);
      VMCB_Write_U32 (VMCB, Off + 4, Limit);
      VMCB_Write_U64 (VMCB, Off + 8, Base);
   end VMCB_Set_Segment;

   procedure Build_X86_NPT_Hierarchy
     (Table    : S2_L2_Table;
      PDPT_PA  : Unsigned_64;
      PD_PA    : Unsigned_64;
      PML4_Out : out Page_512_U64;
      PDPT_Out : out Page_512_U64;
      PD_Out   : out Page_512_U64)
   is
   begin
      PML4_Out := (others => 0);
      PDPT_Out := (others => 0);
      PD_Out   := (others => 0);

      for F in Frame_Index loop
         PD_Out (F) := Table (F);
         pragma Loop_Invariant
           (for all K in 0 .. F => PD_Out (K) = Table (K));
         pragma Loop_Invariant
           (for all K in Max_Frames .. Page_U64_Index'Last => PD_Out (K) = 0);
      end loop;

      PDPT_Out (0) := PD_PA   or 16#07#;
      PML4_Out (0) := PDPT_PA or 16#07#;
   end Build_X86_NPT_Hierarchy;

   procedure Build_X86_Guest_Identity_PT
     (Data_Frame : Allocatable_Frame_Index;
      G_PML4_Out : out Page_512_U64;
      G_PDPT_Out : out Page_512_U64;
      G_PD_Out   : out Page_512_U64)
   is
      Data_PA   : constant Unsigned_64 := Frame_To_Phys_Addr (Data_Frame);
      G_PDPT_PA : constant Unsigned_64 := Data_PA + 16#001F_D000#;
      G_PD_PA   : constant Unsigned_64 := Data_PA + 16#001F_E000#;
   begin
      G_PML4_Out := (others => 0);
      G_PDPT_Out := (others => 0);
      G_PD_Out   := (others => 0);

      G_PML4_Out (0) := G_PDPT_PA or 16#07#;
      G_PDPT_Out (0) := G_PD_PA   or 16#07#;

      for I in Frame_Index loop
         G_PD_Out (I) := (Unsigned_64 (I) * Frame_Size_Bytes) or 16#87#;
         pragma Loop_Invariant
           (for all K in Max_Frames .. Page_U64_Index'Last => G_PD_Out (K) = 0);
      end loop;
   end Build_X86_Guest_Identity_PT;

   procedure Build_X86_Initial_FXSAVE (FX_Out : out X86_FXSAVE_Area) is
   begin
      FX_Out      := (others => 0);
      FX_Out (0)  := 16#7F#; --  FCW = 0x037F (all x87 FP exceptions masked, 64b precision)
      FX_Out (1)  := 16#03#;
      FX_Out (24) := 16#80#; --  MXCSR = 0x1F80 (all SIMD FP exceptions masked)
      FX_Out (25) := 16#1F#;
   end Build_X86_Initial_FXSAVE;

   procedure Build_X86_Initial_VMCB
     (Cell               : Cell_ID;
      Code_Frame         : Allocatable_Frame_Index;
      Data_Frame         : Allocatable_Frame_Index;
      Rogue_Target_Frame : Allocatable_Frame_Index;
      Saved_NCR3         : Unsigned_64;
      VMCB_Out           : out Page_4K_Bytes;
      GPRs_Out           : out X86_Guest_GPRs;
      Entry_PA_Out       : out Unsigned_64)
   is
      Code_PA  : constant Unsigned_64 := Frame_To_Phys_Addr (Code_Frame);
      Data_PA  : constant Unsigned_64 := Frame_To_Phys_Addr (Data_Frame);
      Rogue_PA : constant Unsigned_64 := Frame_To_Phys_Addr (Rogue_Target_Frame);
   begin
      VMCB_Out := (others => 0);

      --  Control Area (+0x000..0x3FF):
      --  INTERCEPT_INTR (bit 0) + V_INTR_MASKING (bit 24 at +0x060) guarantee
      --  physical timer/IPI preemption even when guest masks RFLAGS.IF = 0 (CLI)!
      VMCB_Write_U32 (VMCB_Out, VMCB_Off_Intercept_Misc1, X86_VMCB_Intercept_Misc1_Preempt);
      VMCB_Write_U32 (VMCB_Out, VMCB_Off_Intercept_Misc2, X86_VMCB_Intercept_Misc2_Val);
      VMCB_Write_U32 (VMCB_Out, VMCB_Off_Guest_ASID,      Encode_X86_Safe_ASID (Cell));
      VMCB_Write_U8  (VMCB_Out, VMCB_Off_TLB_Control,     1);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_VIntr,           X86_VMCB_VIntr_Masking_Val);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_NP_Enable,       1);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_NCR3,            Saved_NCR3);

      --  State Save Area (+0x400..0xFFF): 64-bit Long Mode Ring-0 Guest Cell
      VMCB_Set_Segment (VMCB_Out, VMCB_Off_ES, 16#0010#, 16#0C93#, 16#FFFF_FFFF#, 0);
      VMCB_Set_Segment (VMCB_Out, VMCB_Off_CS, 16#0008#, 16#0A9B#, 16#FFFF_FFFF#, 0);
      VMCB_Set_Segment (VMCB_Out, VMCB_Off_SS, 16#0010#, 16#0C93#, 16#FFFF_FFFF#, 0);
      VMCB_Set_Segment (VMCB_Out, VMCB_Off_DS, 16#0010#, 16#0C93#, 16#FFFF_FFFF#, 0);
      VMCB_Write_U8  (VMCB_Out, VMCB_Off_CPL,    0);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_EFER,   16#0000_0000_0000_1D00#);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_CR4,    16#0000_0000_0000_0620#);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_CR3,    Data_PA + 16#001F_C000#);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_CR0,    16#0000_0000_8001_0033#);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_DR7,    16#0000_0000_0000_0400#);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_DR6,    16#0000_0000_FFFF_0FF0#);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_RFLAGS, 16#0000_0000_0000_0002#);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_RIP,    Code_PA);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_RSP,    Data_PA + X86_Guest_Stack_Offset);
      VMCB_Write_U64 (VMCB_Out, VMCB_Off_GPAT,   16#0007_0406_0007_0406#);

      GPRs_Out      := (others => 0);
      GPRs_Out (10) := Unsigned_64 (Cell);
      GPRs_Out (11) := Data_PA;
      GPRs_Out (12) := Rogue_PA;

      Entry_PA_Out := Code_PA;
   end Build_X86_Initial_VMCB;

   procedure Prepare_X86_Guest_Step
     (VMCB     : in out Page_4K_Bytes;
      GPRs     : in out X86_Guest_GPRs;
      Ret_Val0 : Unsigned_64;
      Ret_Val1 : Unsigned_64)
   is
   begin
      VMCB_Write_U64 (VMCB, VMCB_Off_RAX, Ret_Val0);
      VMCB_Write_U8  (VMCB, VMCB_Off_TLB_Control, 1);
      GPRs (0) := Ret_Val1;
   end Prepare_X86_Guest_Step;

   procedure Decode_X86_Guest_Exit
     (VMCB      : in out Page_4K_Bytes;
      GPRs      : X86_Guest_GPRs;
      Exit_Info : out Guest_Exit_Info)
   is
      Exit_Code : constant Unsigned_64 := VMCB_Read_U64 (VMCB, VMCB_Off_Exit_Code);
      Exit_Inf2 : constant Unsigned_64 := VMCB_Read_U64 (VMCB, VMCB_Off_Exit_Info2);
      Cur_RIP   : constant Unsigned_64 := VMCB_Read_U64 (VMCB, VMCB_Off_RIP);
   begin
      if Exit_Code = 16#0081# and then Cur_RIP <= Unsigned_64'Last - 3 then
         --  VMEXIT_VMMCALL (3-byte instruction 0F 01 D9)
         VMCB_Write_U64 (VMCB, VMCB_Off_RIP, Cur_RIP + 3);
         Exit_Info :=
           (Kind      => Exit_Hypercall,
            Arg0      => GPRs (4), --  %rdi
            Arg1      => GPRs (3), --  %rsi
            Arg2      => GPRs (2), --  %rdx
            Fault_GPA => 0,
            Syndrome  => Exit_Code);
      elsif Exit_Code = 16#0060# then
         --  VMEXIT_INTR: Hardware LAPIC Timer / Preemption IPI Intercept
         Exit_Info :=
           (Kind      => Exit_Timer_Preempt,
            Arg0      => 0,
            Arg1      => 0,
            Arg2      => 0,
            Fault_GPA => 0,
            Syndrome  => Exit_Code);
      elsif Exit_Code = 16#0078# and then Cur_RIP <= Unsigned_64'Last - 1 then
         --  VMEXIT_HLT (1-byte instruction F4): Cooperative guest idle/yield
         VMCB_Write_U64 (VMCB, VMCB_Off_RIP, Cur_RIP + 1);
         Exit_Info :=
           (Kind      => Exit_Guest_Halt_Yield,
            Arg0      => 0,
            Arg1      => 0,
            Arg2      => 0,
            Fault_GPA => 0,
            Syndrome  => Exit_Code);
      elsif Exit_Code = 16#0400# then
         --  VMEXIT_NPF: Hardware Nested Page Table Fault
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
   end Decode_X86_Guest_Exit;

end NakedHyper_Arch_Spec;
