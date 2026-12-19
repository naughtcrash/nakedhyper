pragma SPARK_Mode (On);

with Interfaces;            use Interfaces;
with NakedHyper_Types;      use NakedHyper_Types;
with NakedHyper_Partitions; use NakedHyper_Partitions;
with NakedHyper_S2MMU;      use NakedHyper_S2MMU;

package NakedHyper_Arch_Spec is

   --  ======================================================================
   --  1. Guest <-> Hypervisor Hypercall ABI & Exit Classification
   --  ======================================================================
   HC_Heartbeat_Poll : constant Unsigned_64 := 1;
   HC_Bus_Send       : constant Unsigned_64 := 2;
   HC_Bus_Recv       : constant Unsigned_64 := 3;
   HC_Sched_Yield    : constant Unsigned_64 := 4;
   HC_Sched_Block    : constant Unsigned_64 := 5;

   Action_Continue           : constant Unsigned_64 := 0;
   Action_Inject_Rogue_Read  : constant Unsigned_64 := 16#BAD0_ACC5#;
   Action_Enter_NonCoop_Spin : constant Unsigned_64 := 16#5E1F_1009#;

   type Guest_Exit_Kind is
     (Exit_Hypercall,
      Exit_Timer_Preempt,
      Exit_Guest_Halt_Yield,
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

   --  ======================================================================
   --  2. Typed Hardware Page-Table, VMCB & CPU Context Structures
   --  ======================================================================
   subtype Page_U64_Index is Natural range 0 .. 511;
   type Page_512_U64 is array (Page_U64_Index) of Unsigned_64
     with Alignment => 4096;

   subtype VMCB_Byte_Index is Natural range 0 .. 4095;
   type Page_4K_Bytes is array (VMCB_Byte_Index) of Byte
     with Alignment => 4096;

   subtype ARM64_Ctx_Index is Natural range 0 .. 38;
   type ARM64_Guest_Ctx is array (ARM64_Ctx_Index) of Unsigned_64
     with Alignment => 64;

   --  Extended ARM64 Guest Context (32 x 128b NEON Q0..Q31 + FPCR/FPSR + 16 EL1 sysregs)
   subtype ARM64_Ext_Ctx_Index is Natural range 0 .. 81;
   type ARM64_Ext_Guest_Ctx is array (ARM64_Ext_Ctx_Index) of Unsigned_64
     with Alignment => 64;

   subtype X86_GPR_Index is Natural range 0 .. 15;
   type X86_Guest_GPRs is array (X86_GPR_Index) of Unsigned_64
     with Alignment => 64;

   --  512-Byte 16B-Aligned x87/MMX/SSE/SIMD Save Area (FXSAVE64 / FXRSTOR64)
   subtype X86_FXSAVE_Index is Natural range 0 .. 511;
   type X86_FXSAVE_Area is array (X86_FXSAVE_Index) of Byte
     with Alignment => 16;

   Pages_4K_Per_Frame       : constant := 512; --  512 x 4 KiB = 2 MiB frame
   Arena_Preserved_Pages_4K : constant := 1;   --  First 4 KiB persistent arena
   Max_Payload_Bytes        : constant := 65_536;

   --  x86-64 Guest Stage-1 Long-Mode Page-Table & Stack offsets inside Data_Frame
   X86_Guest_Stack_Offset   : constant Unsigned_64 := 16#001F_B000#;
   X86_Guest_PML4_Page_4K   : constant := 508; --  +0x1FC000
   X86_Guest_PDPT_Page_4K   : constant := 509; --  +0x1FD000
   X86_Guest_PD_Page_4K     : constant := 510; --  +0x1FE000

   --  ARM64 Guest Stack offset inside Data_Frame & EL2 Preemption IRQ Sentinel
   ARM64_Guest_Stack_Offset : constant Unsigned_64 := 65_536;
   ARM64_SPSR_EL1h_Masked   : constant Unsigned_64 := 16#0000_03C5#;
   ARM64_EC_EL2_IRQ_Preempt : constant Unsigned_64 := 16#3F#;

   --  AMD-V Hardware Preemption & ASID Constants
   X86_VMCB_Intercept_Misc1_Preempt : constant Unsigned_32 := 16#8100_0001#; --  INTR | HLT | SHUTDOWN
   X86_VMCB_Intercept_Misc2_Val     : constant Unsigned_32 := 16#0000_0003#; --  VMRUN | VMMCALL
   X86_VMCB_VIntr_Masking_Val       : constant Unsigned_64 := 16#0000_0000_0100_0000#;
   X86_Max_Safe_ASID                : constant Unsigned_32 := 15;

   --  AMD-V VMCB Architectural Offsets (AMD64 APM Vol. 2 Appendix B)
   VMCB_Off_Intercept_Misc1 : constant := 16#00C#;
   VMCB_Off_Intercept_Misc2 : constant := 16#010#;
   VMCB_Off_Guest_ASID      : constant := 16#058#;
   VMCB_Off_TLB_Control     : constant := 16#05C#;
   VMCB_Off_VIntr           : constant := 16#060#;
   VMCB_Off_Exit_Code       : constant := 16#070#;
   VMCB_Off_Exit_Info2      : constant := 16#080#;
   VMCB_Off_NP_Enable       : constant := 16#090#;
   VMCB_Off_NCR3            : constant := 16#0B0#;
   VMCB_Off_ES              : constant := 16#400#;
   VMCB_Off_CS              : constant := 16#410#;
   VMCB_Off_SS              : constant := 16#420#;
   VMCB_Off_DS              : constant := 16#430#;
   VMCB_Off_CPL             : constant := 16#4CB#;
   VMCB_Off_EFER            : constant := 16#4D0#;
   VMCB_Off_CR4             : constant := 16#548#;
   VMCB_Off_CR3             : constant := 16#550#;
   VMCB_Off_CR0             : constant := 16#558#;
   VMCB_Off_DR7             : constant := 16#560#;
   VMCB_Off_DR6             : constant := 16#568#;
   VMCB_Off_RFLAGS          : constant := 16#570#;
   VMCB_Off_RIP             : constant := 16#578#;
   VMCB_Off_RSP             : constant := 16#5D8#;
   VMCB_Off_RAX             : constant := 16#5F8#;
   VMCB_Off_GPAT            : constant := 16#668#;

   subtype Frame_Page_4K_Offset is Natural range 0 .. Pages_4K_Per_Frame - 1;
   subtype Frame_Page_4K_Count  is Positive range 1 .. Pages_4K_Per_Frame;

   --  ======================================================================
   --  3. Physical Address, Alignment, Boot & Scrubbing Policy Validation
   --  ======================================================================
   function Is_4K_Aligned_48Bit_PA (PA : Unsigned_64) return Boolean is
     ((PA and 16#FFFF_0000_0000_0FFF#) = 0);

   function Expected_Cell_Frame_PA
     (Arch : Target_Arch;
      F    : Frame_Index) return Unsigned_64
   is
     (if Arch = Arch_ARM64_EL2 then Frame_To_ARM64_PA (F)
      else Frame_To_Phys_Addr (F))
   with
     Post => (Expected_Cell_Frame_PA'Result mod Frame_Size_Bytes) = 0
             and then Is_4K_Aligned_48Bit_PA (Expected_Cell_Frame_PA'Result);

   function Validate_Cell_Entry_PA
     (Arch       : Target_Arch;
      Code_Frame : Allocatable_Frame_Index;
      Entry_PA   : Unsigned_64) return Boolean
   is
     (Entry_PA = Expected_Cell_Frame_PA (Arch, Code_Frame));

   function Validate_Payload_Length (Len : Natural) return Boolean is
     (Len in 1 .. Max_Payload_Bytes);

   function Validate_Boot_Config
     (Online_Cores   : Natural;
      Virt_Supported : Boolean) return Boolean
   is
     (Virt_Supported and then Online_Cores in 3 .. Max_Cores);

   function S2_Table_Hardware_Safe
     (Table : S2_L2_Table;
      Arch  : Target_Arch) return Boolean
   is
     ((for all F in Hypervisor_Frame_Index => Table (F) = 0)
      and then
      (for all F in Frame_Index =>
         (if Arch = Arch_ARM64_EL2 then
             not (ARM64_S2_Is_Writable (Table (F))
                  and then ARM64_S2_Is_Executable (Table (F)))
          else
             not (X86_NPT_Is_Writable (Table (F))
                  and then X86_NPT_Is_Executable (Table (F))))));

   type Cell_Scrub_Plan is record
      Code_Frame         : Allocatable_Frame_Index := 8;
      Code_Start_Page_4K : Frame_Page_4K_Offset    := 0;
      Code_Page_Count_4K : Frame_Page_4K_Count     := Pages_4K_Per_Frame;
      Data_Frame         : Allocatable_Frame_Index := 9;
      Data_Start_Page_4K : Frame_Page_4K_Offset    := 0;
      Data_Page_Count_4K : Frame_Page_4K_Count     := Pages_4K_Per_Frame;
      Preserving_Arena   : Boolean                 := False;
   end record;

   function Scrub_Plan_Covers_Required_Regions (Plan : Cell_Scrub_Plan) return Boolean is
     (Plan.Code_Frame /= Plan.Data_Frame
      and then Plan.Code_Start_Page_4K = 0
      and then Plan.Code_Page_Count_4K = Pages_4K_Per_Frame
      and then Plan.Data_Start_Page_4K + Plan.Data_Page_Count_4K = Pages_4K_Per_Frame
      and then (if Plan.Preserving_Arena then
                   Plan.Data_Start_Page_4K = Arena_Preserved_Pages_4K
                   and then Plan.Data_Page_Count_4K = Pages_4K_Per_Frame - Arena_Preserved_Pages_4K
                else
                   Plan.Data_Start_Page_4K = 0
                   and then Plan.Data_Page_Count_4K = Pages_4K_Per_Frame));

   procedure Compute_Cell_Scrub_Plan
     (P              : Partition_Table;
      Cell           : Cell_ID;
      Code_Frame     : Allocatable_Frame_Index;
      Data_Frame     : Allocatable_Frame_Index;
      Preserve_Arena : Boolean;
      Arena_Valid    : Boolean;
      Plan_Out       : out Cell_Scrub_Plan;
      Status         : out Status_Code)
   with
     Global => null,
     Pre    => Partition_Well_Formed (P),
     Post   => (if Status = Status_OK then
                   Code_Frame /= Data_Frame
                   and then Cell_Owns_Frame (P, Cell, Code_Frame)
                   and then P.Frames (Code_Frame).Perm = Perm_RX
                   and then not P.Frames (Code_Frame).Is_Arena
                   and then Cell_Owns_Frame (P, Cell, Data_Frame)
                   and then P.Frames (Data_Frame).Perm = Perm_RW
                   and then P.Frames (Data_Frame).Is_Arena
                   and then Plan_Out.Code_Frame = Code_Frame
                   and then Plan_Out.Data_Frame = Data_Frame
                   and then Plan_Out.Preserving_Arena = (Preserve_Arena and then Arena_Valid)
                   and then Scrub_Plan_Covers_Required_Regions (Plan_Out)
                else
                   Status = Status_Permission_Denied);

   --  ======================================================================
   --  4. ARM64 EL2 Stage-2 Hierarchy, VTTBR_EL2, Context & Exit Verification
   --  ======================================================================
   function Encode_ARM64_VTTBR
     (Cell  : Cell_ID;
      L1_PA : Unsigned_64) return Unsigned_64
   with
     Global => null,
     Pre    => Is_4K_Aligned_48Bit_PA (L1_PA),
     Post   => Shift_Right (Encode_ARM64_VTTBR'Result, 48) = Unsigned_64 (Cell)
               and then Shift_Right (Encode_ARM64_VTTBR'Result, 48) >= 1
               and then (Encode_ARM64_VTTBR'Result and 16#0000_FFFF_FFFF_F000#) = L1_PA;

   procedure Build_ARM64_S2_Hierarchy
     (Table  : S2_L2_Table;
      L2_PA  : Unsigned_64;
      L1_Out : out Page_512_U64;
      L2_Out : out Page_512_U64)
   with
     Global => null,
     Pre    => S2_Table_Hardware_Safe (Table, Arch_ARM64_EL2)
               and then Is_4K_Aligned_48Bit_PA (L2_PA),
     Post   => L1_Out (1) = (L2_PA or 16#0000_0000_0000_0003#)
               and then (for all I in Page_U64_Index =>
                           (if I /= 1 then L1_Out (I) = 0))
               and then (for all F in Hypervisor_Frame_Index => L2_Out (F) = 0)
               and then (for all F in Frame_Index => L2_Out (F) = Table (F))
               and then (for all I in Max_Frames .. Page_U64_Index'Last => L2_Out (I) = 0);

   function ARM64_Context_Isolation_Safe
     (Ctx        : ARM64_Guest_Ctx;
      Code_Frame : Allocatable_Frame_Index;
      Data_Frame : Allocatable_Frame_Index) return Boolean
   is
     ((Ctx (33) and 16#0000_001F#) = 16#0000_0005# --  M[4:0] = EL1h (never EL2!)
      and then Ctx (32) = Frame_To_ARM64_PA (Code_Frame)
      and then Ctx (31) = Frame_To_ARM64_PA (Data_Frame) + ARM64_Guest_Stack_Offset);

   procedure Build_ARM64_Initial_Context
     (Cell               : Cell_ID;
      Code_Frame         : Allocatable_Frame_Index;
      Data_Frame         : Allocatable_Frame_Index;
      Rogue_Target_Frame : Allocatable_Frame_Index;
      Saved_VTTBR        : Unsigned_64;
      Ctx_Out            : out ARM64_Guest_Ctx;
      Entry_PA_Out       : out Unsigned_64)
   with
     Global => null,
     Pre    => Code_Frame /= Data_Frame,
     Post   => ARM64_Context_Isolation_Safe (Ctx_Out, Code_Frame, Data_Frame)
               and then Ctx_Out (19) = Unsigned_64 (Cell)
               and then Ctx_Out (20) = Frame_To_ARM64_PA (Data_Frame)
               and then Ctx_Out (21) = Frame_To_ARM64_PA (Rogue_Target_Frame)
               and then Ctx_Out (33) = ARM64_SPSR_EL1h_Masked
               and then Ctx_Out (34) = Saved_VTTBR
               and then Entry_PA_Out = Frame_To_ARM64_PA (Code_Frame);

   procedure Build_ARM64_Initial_Ext_Context
     (Ext_Out : out ARM64_Ext_Guest_Ctx)
   with
     Global => null,
     Post   => (for all I in 0 .. 65 => Ext_Out (I) = 0)
               and then Ext_Out (67) = 16#0000_0000_30D0_0800#
               and then Ext_Out (79) = 16#0000_0000_0030_0000#;

   procedure Prepare_ARM64_Guest_Step
     (Ctx      : in out ARM64_Guest_Ctx;
      Ret_Val0 : Unsigned_64;
      Ret_Val1 : Unsigned_64)
   with
     Global => null,
     Post   => Ctx (0) = Ret_Val0
               and then Ctx (1) = Ret_Val1
               and then (for all I in 2 .. ARM64_Ctx_Index'Last => Ctx (I) = Ctx'Old (I));

   function Decode_ARM64_Guest_Exit
     (Ctx : ARM64_Guest_Ctx) return Guest_Exit_Info
   with
     Global => null,
     Post   => Decode_ARM64_Guest_Exit'Result.Syndrome = Ctx (35)
               and then
               (if (Shift_Right (Ctx (35), 26) and 16#3F#) = 16#16# then
                   Decode_ARM64_Guest_Exit'Result.Kind = Exit_Hypercall
                   and then Decode_ARM64_Guest_Exit'Result.Arg0 = Ctx (0)
                   and then Decode_ARM64_Guest_Exit'Result.Arg1 = Ctx (1)
                   and then Decode_ARM64_Guest_Exit'Result.Arg2 = Ctx (2)
                elsif (Shift_Right (Ctx (35), 26) and 16#3F#) = ARM64_EC_EL2_IRQ_Preempt then
                   Decode_ARM64_Guest_Exit'Result.Kind = Exit_Timer_Preempt
                   and then Decode_ARM64_Guest_Exit'Result.Fault_GPA = 0
                elsif (Shift_Right (Ctx (35), 26) and 16#3F#) = 16#01# then
                   Decode_ARM64_Guest_Exit'Result.Kind = Exit_Guest_Halt_Yield
                   and then Decode_ARM64_Guest_Exit'Result.Fault_GPA = 0
                elsif (Shift_Right (Ctx (35), 26) and 16#3F#) in 16#20# | 16#24# then
                   Decode_ARM64_Guest_Exit'Result.Kind = Exit_Stage2_Violation
                   and then Decode_ARM64_Guest_Exit'Result.Fault_GPA =
                              (Shift_Left (Ctx (37) and 16#0000_FFFF_FFFF_FFF0#, 8)
                               or (Ctx (36) and 16#0FFF#))
                else
                   Decode_ARM64_Guest_Exit'Result.Kind = Exit_Unexpected_Trap
                   and then Decode_ARM64_Guest_Exit'Result.Fault_GPA = Ctx (36));

   --  ======================================================================
   --  5. x86-64 AMD-V Pure Byte-Packed VMCB, NPT & VMEXIT Verification
   --  ======================================================================
   procedure VMCB_Write_U8
     (VMCB : in out Page_4K_Bytes;
      Off  : VMCB_Byte_Index;
      Val  : Byte)
   with
     Global => null,
     Post   => VMCB (Off) = Val
               and then (for all K in VMCB_Byte_Index =>
                           (if K /= Off then VMCB (K) = VMCB'Old (K)));

   procedure VMCB_Write_U16
     (VMCB : in out Page_4K_Bytes;
      Off  : Natural;
      Val  : Unsigned_16)
   with
     Global => null,
     Pre    => Off <= 4094,
     Post   => (for all K in VMCB_Byte_Index =>
                  (if K < Off or else K > Off + 1 then VMCB (K) = VMCB'Old (K)));

   function VMCB_Read_U32
     (VMCB : Page_4K_Bytes;
      Off  : Natural) return Unsigned_32
   is
     (Unsigned_32 (VMCB (Off + 0))
      or Shift_Left (Unsigned_32 (VMCB (Off + 1)), 8)
      or Shift_Left (Unsigned_32 (VMCB (Off + 2)), 16)
      or Shift_Left (Unsigned_32 (VMCB (Off + 3)), 24))
   with
     Global => null,
     Pre    => Off <= 4092;

   procedure VMCB_Write_U32
     (VMCB : in out Page_4K_Bytes;
      Off  : Natural;
      Val  : Unsigned_32)
   with
     Global => null,
     Pre    => Off <= 4092,
     Post   => VMCB_Read_U32 (VMCB, Off) = Val
               and then (for all K in VMCB_Byte_Index =>
                           (if K < Off or else K > Off + 3 then VMCB (K) = VMCB'Old (K)));

   function VMCB_Read_U64
     (VMCB : Page_4K_Bytes;
      Off  : Natural) return Unsigned_64
   is
     (Unsigned_64 (VMCB (Off + 0))
      or Shift_Left (Unsigned_64 (VMCB (Off + 1)), 8)
      or Shift_Left (Unsigned_64 (VMCB (Off + 2)), 16)
      or Shift_Left (Unsigned_64 (VMCB (Off + 3)), 24)
      or Shift_Left (Unsigned_64 (VMCB (Off + 4)), 32)
      or Shift_Left (Unsigned_64 (VMCB (Off + 5)), 40)
      or Shift_Left (Unsigned_64 (VMCB (Off + 6)), 48)
      or Shift_Left (Unsigned_64 (VMCB (Off + 7)), 56))
   with
     Global => null,
     Pre    => Off <= 4088;

   procedure VMCB_Write_U64
     (VMCB : in out Page_4K_Bytes;
      Off  : Natural;
      Val  : Unsigned_64)
   with
     Global => null,
     Pre    => Off <= 4088,
     Post   => VMCB_Read_U64 (VMCB, Off) = Val
               and then (for all K in VMCB_Byte_Index =>
                           (if K < Off or else K > Off + 7 then VMCB (K) = VMCB'Old (K)));

   procedure VMCB_Set_Segment
     (VMCB     : in out Page_4K_Bytes;
      Off      : Natural;
      Selector : Unsigned_16;
      Attrib   : Unsigned_16;
      Limit    : Unsigned_32;
      Base     : Unsigned_64)
   with
     Global => null,
     Pre    => Off <= 4080,
     Post   => (for all K in VMCB_Byte_Index =>
                  (if K < Off or else K > Off + 15 then VMCB (K) = VMCB'Old (K)));

   procedure Build_X86_NPT_Hierarchy
     (Table    : S2_L2_Table;
      PDPT_PA  : Unsigned_64;
      PD_PA    : Unsigned_64;
      PML4_Out : out Page_512_U64;
      PDPT_Out : out Page_512_U64;
      PD_Out   : out Page_512_U64)
   with
     Global => null,
     Pre    => S2_Table_Hardware_Safe (Table, Arch_X86_64_SVM)
               and then Is_4K_Aligned_48Bit_PA (PDPT_PA)
               and then Is_4K_Aligned_48Bit_PA (PD_PA),
     Post   => PML4_Out (0) = (PDPT_PA or 16#07#)
               and then (for all I in 1 .. Page_U64_Index'Last => PML4_Out (I) = 0)
               and then PDPT_Out (0) = (PD_PA or 16#07#)
               and then (for all I in 1 .. Page_U64_Index'Last => PDPT_Out (I) = 0)
               and then (for all F in Hypervisor_Frame_Index => PD_Out (F) = 0)
               and then (for all F in Frame_Index => PD_Out (F) = Table (F))
               and then (for all I in Max_Frames .. Page_U64_Index'Last => PD_Out (I) = 0);

   procedure Build_X86_Guest_Identity_PT
     (Data_Frame : Allocatable_Frame_Index;
      G_PML4_Out : out Page_512_U64;
      G_PDPT_Out : out Page_512_U64;
      G_PD_Out   : out Page_512_U64)
   with
     Global => null,
     Post   => G_PML4_Out (0) = (Frame_To_Phys_Addr (Data_Frame) + 16#001F_D000# or 16#07#)
               and then (for all I in 1 .. Page_U64_Index'Last => G_PML4_Out (I) = 0)
               and then G_PDPT_Out (0) = (Frame_To_Phys_Addr (Data_Frame) + 16#001F_E000# or 16#07#)
               and then (for all I in 1 .. Page_U64_Index'Last => G_PDPT_Out (I) = 0)
               and then (for all I in Max_Frames .. Page_U64_Index'Last => G_PD_Out (I) = 0);

   function Encode_X86_Safe_ASID (Cell : Cell_ID) return Unsigned_32 is
     (1 + (Unsigned_32 (Cell - 1) mod X86_Max_Safe_ASID))
   with
     Global => null,
     Post   => Encode_X86_Safe_ASID'Result in 1 .. X86_Max_Safe_ASID
               and then (if Cell <= Positive (X86_Max_Safe_ASID) then
                            Encode_X86_Safe_ASID'Result = Unsigned_32 (Cell));

   procedure Build_X86_Initial_FXSAVE (FX_Out : out X86_FXSAVE_Area)
   with
     Global => null,
     Post   => FX_Out (0) = 16#7F#
               and then FX_Out (1) = 16#03#
               and then FX_Out (24) = 16#80#
               and then FX_Out (25) = 16#1F#;

   function X86_VMCB_Isolation_Safe
     (VMCB : Page_4K_Bytes;
      Cell : Cell_ID) return Boolean
   is
     (VMCB_Read_U64 (VMCB, VMCB_Off_NP_Enable) = 1
      and then VMCB_Read_U32 (VMCB, VMCB_Off_Guest_ASID) = Encode_X86_Safe_ASID (Cell)
      and then VMCB_Read_U32 (VMCB, VMCB_Off_Intercept_Misc1) = X86_VMCB_Intercept_Misc1_Preempt
      and then VMCB_Read_U32 (VMCB, VMCB_Off_Intercept_Misc2) = X86_VMCB_Intercept_Misc2_Val
      and then VMCB_Read_U64 (VMCB, VMCB_Off_VIntr) = X86_VMCB_VIntr_Masking_Val);

   procedure Build_X86_Initial_VMCB
     (Cell               : Cell_ID;
      Code_Frame         : Allocatable_Frame_Index;
      Data_Frame         : Allocatable_Frame_Index;
      Rogue_Target_Frame : Allocatable_Frame_Index;
      Saved_NCR3         : Unsigned_64;
      VMCB_Out           : out Page_4K_Bytes;
      GPRs_Out           : out X86_Guest_GPRs;
      Entry_PA_Out       : out Unsigned_64)
   with
     Global => null,
     Pre    => Code_Frame /= Data_Frame,
     Post   => X86_VMCB_Isolation_Safe (VMCB_Out, Cell)
               and then VMCB_Read_U64 (VMCB_Out, VMCB_Off_NCR3) = Saved_NCR3
               and then VMCB_Read_U64 (VMCB_Out, VMCB_Off_RIP) = Frame_To_Phys_Addr (Code_Frame)
               and then VMCB_Read_U64 (VMCB_Out, VMCB_Off_RSP) =
                          Frame_To_Phys_Addr (Data_Frame) + X86_Guest_Stack_Offset
               and then GPRs_Out (10) = Unsigned_64 (Cell)
               and then GPRs_Out (11) = Frame_To_Phys_Addr (Data_Frame)
               and then GPRs_Out (12) = Frame_To_Phys_Addr (Rogue_Target_Frame)
               and then Entry_PA_Out = Frame_To_Phys_Addr (Code_Frame);

   procedure Prepare_X86_Guest_Step
     (VMCB     : in out Page_4K_Bytes;
      GPRs     : in out X86_Guest_GPRs;
      Ret_Val0 : Unsigned_64;
      Ret_Val1 : Unsigned_64)
   with
     Global => null,
     Post   => VMCB_Read_U64 (VMCB, VMCB_Off_RAX) = Ret_Val0
               and then VMCB (VMCB_Off_TLB_Control) = 1
               and then GPRs (0) = Ret_Val1
               and then VMCB_Read_U64 (VMCB, VMCB_Off_NP_Enable) =
                          VMCB_Read_U64 (VMCB'Old, VMCB_Off_NP_Enable)
               and then VMCB_Read_U64 (VMCB, VMCB_Off_NCR3) =
                          VMCB_Read_U64 (VMCB'Old, VMCB_Off_NCR3)
               and then VMCB_Read_U32 (VMCB, VMCB_Off_Intercept_Misc1) =
                          VMCB_Read_U32 (VMCB'Old, VMCB_Off_Intercept_Misc1)
               and then VMCB_Read_U64 (VMCB, VMCB_Off_VIntr) =
                          VMCB_Read_U64 (VMCB'Old, VMCB_Off_VIntr);

   procedure Decode_X86_Guest_Exit
     (VMCB      : in out Page_4K_Bytes;
      GPRs      : X86_Guest_GPRs;
      Exit_Info : out Guest_Exit_Info)
   with
     Global => null,
     Post   => VMCB_Read_U64 (VMCB, VMCB_Off_NP_Enable) =
                 VMCB_Read_U64 (VMCB'Old, VMCB_Off_NP_Enable)
               and then VMCB_Read_U64 (VMCB, VMCB_Off_NCR3) =
                 VMCB_Read_U64 (VMCB'Old, VMCB_Off_NCR3)
               and then VMCB_Read_U32 (VMCB, VMCB_Off_Intercept_Misc1) =
                 VMCB_Read_U32 (VMCB'Old, VMCB_Off_Intercept_Misc1)
               and then VMCB_Read_U64 (VMCB, VMCB_Off_VIntr) =
                 VMCB_Read_U64 (VMCB'Old, VMCB_Off_VIntr)
               and then
               (if VMCB_Read_U64 (VMCB'Old, VMCB_Off_Exit_Code) = 16#0081#
                  and then VMCB_Read_U64 (VMCB'Old, VMCB_Off_RIP) <= Unsigned_64'Last - 3
                then
                   Exit_Info.Kind = Exit_Hypercall
                   and then Exit_Info.Arg0 = GPRs (4)
                   and then Exit_Info.Arg1 = GPRs (3)
                   and then Exit_Info.Arg2 = GPRs (2)
                   and then VMCB_Read_U64 (VMCB, VMCB_Off_RIP) =
                              VMCB_Read_U64 (VMCB'Old, VMCB_Off_RIP) + 3
                elsif VMCB_Read_U64 (VMCB'Old, VMCB_Off_Exit_Code) = 16#0060# then
                   Exit_Info.Kind = Exit_Timer_Preempt
                   and then VMCB_Read_U64 (VMCB, VMCB_Off_RIP) =
                              VMCB_Read_U64 (VMCB'Old, VMCB_Off_RIP)
                elsif VMCB_Read_U64 (VMCB'Old, VMCB_Off_Exit_Code) = 16#0078#
                  and then VMCB_Read_U64 (VMCB'Old, VMCB_Off_RIP) <= Unsigned_64'Last - 1
                then
                   Exit_Info.Kind = Exit_Guest_Halt_Yield
                   and then VMCB_Read_U64 (VMCB, VMCB_Off_RIP) =
                              VMCB_Read_U64 (VMCB'Old, VMCB_Off_RIP) + 1
                elsif VMCB_Read_U64 (VMCB'Old, VMCB_Off_Exit_Code) = 16#0400# then
                   Exit_Info.Kind = Exit_Stage2_Violation
                   and then Exit_Info.Fault_GPA =
                              VMCB_Read_U64 (VMCB'Old, VMCB_Off_Exit_Info2)
                else
                   Exit_Info.Kind = Exit_Unexpected_Trap);

end NakedHyper_Arch_Spec;
