pragma SPARK_Mode (Off);

with NakedHyper_HW_Policy; use NakedHyper_HW_Policy;
with System;
with System.Storage_Elements;         use System.Storage_Elements;
with NakedCore;
with NakedCore.Arch.X86_64.IO;        use NakedCore.Arch.X86_64.IO;
with NakedCore.Arch.X86_64.Platform;
with NakedCore.Boot;
with NakedCore.CPU;
with NakedCore.Drivers.Serial;
with NakedHyper_Crypto;               use NakedHyper_Crypto;
with NakedHyper_Runtime;

package body NakedHyper_HW is

   --  Local APIC Timer Registers (per-core banked MMIO at LAPIC_Phys_Base)
   LAPIC_Off_LVT_Timer  : constant Unsigned_64 := 16#0320#;
   LAPIC_Off_Timer_Init : constant Unsigned_64 := 16#0380#;
   LAPIC_Off_Timer_Curr : constant Unsigned_64 := 16#0390#;
   LAPIC_Off_Timer_Div  : constant Unsigned_64 := 16#03E0#;

   --  One-Shot mode (bits 18:17 = 00), Unmasked (bit 16 = 0), Vector 239 (0xEF)
   LAPIC_LVT_OneShot_Vec239 : constant Unsigned_32 := 16#0000_00EF#;
   LAPIC_LVT_Masked_Vec239  : constant Unsigned_32 := 16#0001_00EF#;
   LAPIC_Div_By_1           : constant Unsigned_32 := 16#0000_000B#;

   Global_Lock_Byte : aliased NakedCore.Byte := 0 with Alignment => 64;
   Boot_Ready_Val   : aliased Unsigned_64    := 0 with Alignment => 64;
   Core_SVM_Ready   : array (0 .. 15) of Boolean := (others => False);
   Boot_TSC_0       : Unsigned_64        := 0;
   Cached_TSC_Hz    : Valid_HW_Timer_Hz  := 2_000_000_000;
   Cached_LAPIC_Hz  : Valid_HW_Timer_Hz  := 1_000_000_000;
   LAPIC_Base_PA    : Unsigned_64        := 16#FEE0_0000#;

   --  Runtime & Ghost tracking state mirroring formal hardware postconditions
   Ghost_Lock_Flag  : Boolean := False;
   Ghost_Boot_Flag  : Boolean := False;
   Cell_S2_Ready    : array (Cell_ID) of Boolean := (others => False);
   Cell_Load_Ready  : array (Cell_ID) of Boolean := (others => False);
   Ghost_S2_Flags   : Ghost_Cell_Flag_Map := (others => False) with Ghost;
   Ghost_Load_Flags : Ghost_Cell_Flag_Map := (others => False) with Ghost;

   --  4 KiB-aligned AMD-V & 16B-aligned FXSAVE64 Structures per Core / per Cell
   --  Per AMD64 APM Vol. 2 15.5.1, Host_VMSAVE_Area is strictly separate from VM_HSAVE_PA!
   Host_Save_Area   : array (0 .. 15) of aliased Page_4K_Bytes :=
     (others => (others => 0));
   Host_VMSAVE_Area : array (0 .. 15) of aliased Page_4K_Bytes :=
     (others => (others => 0));
   Host_FXSAVE_Area : array (0 .. 15) of aliased X86_FXSAVE_Area :=
     (others => (others => 0));

   Cell_VMCB        : array (Cell_ID) of aliased Page_4K_Bytes :=
     (others => (others => 0));
   Cell_NPT_PML4    : array (Cell_ID) of aliased Page_512_U64 :=
     (others => (others => 0));
   Cell_NPT_PDPT    : array (Cell_ID) of aliased Page_512_U64 :=
     (others => (others => 0));
   Cell_NPT_PD      : array (Cell_ID) of aliased Page_512_U64 :=
     (others => (others => 0));
   Cell_GPRs        : array (Cell_ID) of aliased X86_Guest_GPRs :=
     (others => (others => 0));
   Cell_FXSAVE      : array (Cell_ID) of aliased X86_FXSAVE_Area :=
     (others => (others => 0));

   --  Assembly Primitives from svm_lowlevel.S & guest_cells_x86.S
   function nh_x86_has_svm_npt return Unsigned_64
     with Import, Convention => C, External_Name => "nh_x86_has_svm_npt";

   procedure nh_x86_svm_enable_core (Hsave_PA : Unsigned_64)
     with Import, Convention => C, External_Name => "nh_x86_svm_enable_core";

   procedure nh_x86_svm_vmrun
     (VMCB_PA   : Unsigned_64;
      GPRs_Addr : System.Address)
     with Import, Convention => C, External_Name => "nh_x86_svm_vmrun";

   procedure nh_x86_svm_vmsave (VMCB_PA : Unsigned_64)
     with Import, Convention => C, External_Name => "nh_x86_svm_vmsave";

   procedure nh_x86_svm_vmload (VMCB_PA : Unsigned_64)
     with Import, Convention => C, External_Name => "nh_x86_svm_vmload";

   procedure nh_x86_fxsave64 (FX_Addr : System.Address)
     with Import, Convention => C, External_Name => "nh_x86_fxsave64";

   procedure nh_x86_fxrstor64 (FX_Addr : System.Address)
     with Import, Convention => C, External_Name => "nh_x86_fxrstor64";

   procedure nh_x86_svm_clgi
     with Import, Convention => C, External_Name => "nh_x86_svm_clgi";

   procedure nh_x86_svm_drain_intr
     with Import, Convention => C, External_Name => "nh_x86_svm_drain_intr";

   Guest_V1_Start : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_x86_v1_start";
   Guest_V1_End   : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_x86_v1_end";
   Guest_V2_Start : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_x86_v2_start";
   Guest_V2_End   : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_x86_v2_end";

   --  ======================================================================
   --  1. Ghost & Readiness Queries
   --  ======================================================================
   function Ghost_Lock_Held return Boolean is (Ghost_Lock_Flag);
   function Ghost_Boot_Published return Boolean is (Ghost_Boot_Flag);
   function Ghost_S2_Map return Ghost_Cell_Flag_Map is (Ghost_S2_Flags);
   function Ghost_Payload_Map return Ghost_Cell_Flag_Map is (Ghost_Load_Flags);

   function HW_Is_Cell_Ready (Cell : Cell_ID) return Boolean is
   begin
      return Cell_S2_Ready (Cell) and then Cell_Load_Ready (Cell);
   end HW_Is_Cell_Ready;

   procedure Arm_LAPIC_OneShot (Quantum_TSC_Ticks : Budget_Ticks) is
   begin
      if Quantum_TSC_Ticks <= 0 then
         MMIO_Write_32 (LAPIC_Base_PA + LAPIC_Off_Timer_Init, 0);
         return;
      end if;
      MMIO_Write_32 (LAPIC_Base_PA + LAPIC_Off_Timer_Div,  LAPIC_Div_By_1);
      MMIO_Write_32 (LAPIC_Base_PA + LAPIC_Off_LVT_Timer,  LAPIC_LVT_OneShot_Vec239);
      MMIO_Write_32
        (LAPIC_Base_PA + LAPIC_Off_Timer_Init,
         LAPIC_Count_For_Quantum (Quantum_TSC_Ticks, Cached_TSC_Hz, Cached_LAPIC_Hz));
   end Arm_LAPIC_OneShot;

   procedure Disarm_LAPIC_Timer is
   begin
      MMIO_Write_32 (LAPIC_Base_PA + LAPIC_Off_Timer_Init, 0);
   end Disarm_LAPIC_Timer;

   procedure Calibrate_LAPIC_Timer is
      Start_Cnt : constant Unsigned_32 := 16#FFFF_FFFF#;
      End_Cnt   : Unsigned_32;
   begin
      MMIO_Write_32 (LAPIC_Base_PA + LAPIC_Off_Timer_Div,  LAPIC_Div_By_1);
      MMIO_Write_32 (LAPIC_Base_PA + LAPIC_Off_LVT_Timer,  LAPIC_LVT_Masked_Vec239);
      MMIO_Write_32 (LAPIC_Base_PA + LAPIC_Off_Timer_Init, Start_Cnt);
      NakedCore.Arch.X86_64.Platform.Delay_Microseconds (2_000);
      End_Cnt := MMIO_Read_32 (LAPIC_Base_PA + LAPIC_Off_Timer_Curr);
      MMIO_Write_32 (LAPIC_Base_PA + LAPIC_Off_Timer_Init, 0);

      Cached_LAPIC_Hz := LAPIC_Hz_From_2ms_Count (Start_Cnt - End_Cnt);
   end Calibrate_LAPIC_Timer;

   --  ======================================================================
   --  2. Secondary Core Bridge, Monotonic TSC & Platform Bring-Up
   --  ======================================================================
   procedure NakedCore_AP_Bridge (Core : NakedCore.Core_ID) is
      C : constant Natural := Natural (Core);
   begin
      if C in 1 .. 15 then
         if not Core_SVM_Ready (C) then
            nh_x86_svm_enable_core
              (Unsigned_64 (To_Integer (Host_Save_Area (C)'Address)));
            --  Keep GIF=0 throughout Host Ring-0; VMRUN automatically sets GIF=1
            --  during guest mode and clears GIF=0 on #VMEXIT!
            nh_x86_svm_clgi;
            Disarm_LAPIC_Timer;
            Core_SVM_Ready (C) := True;
         end if;
         NakedHyper_Runtime.AP_Cell_Worker (Guest_Core_ID (C));
      end if;
   end NakedCore_AP_Bridge;

   function Current_Target_Arch return Target_Arch is
   begin
      return Arch_X86_64_SVM;
   end Current_Target_Arch;

   function HW_Get_Timer_Hz return Valid_HW_Timer_Hz is
   begin
      return Cached_TSC_Hz;
   end HW_Get_Timer_Hz;

   function HW_Read_Timer_Ticks return Monotonic_Ticks is
   begin
      return Clamp_Elapsed
        (Boot_TSC_0, NakedCore.Arch.X86_64.Platform.Clock_Ticks);
   end HW_Read_Timer_Ticks;

   procedure HW_Send_Preempt_IPI (Target_Core : Guest_Core_ID) is
   begin
      NakedCore.CPU.Send_IPI (NakedCore.Core_ID (Target_Core));
   end HW_Send_Preempt_IPI;

   procedure HW_Init_Platform
     (Online_Cores   : out Positive;
      Virt_Supported : out Boolean)
   is
      Online_NC : NakedCore.Core_Count := 1;
      Raw_Hz    : Unsigned_64;
   begin
      NakedCore.CPU.Register_Worker (NakedCore_AP_Bridge'Access);
      NakedCore.Boot.Initialize (Emit_Banner => False);

      Boot_TSC_0    := NakedCore.Arch.X86_64.Platform.Clock_Ticks;
      LAPIC_Base_PA :=
        NakedCore.Arch.X86_64.Platform.Get_Capabilities.LAPIC_Phys_Base;
      Raw_Hz := NakedCore.Arch.X86_64.Platform.TSC_Frequency_Hz;
      Cached_TSC_Hz := Clamp_Timer_Hz (Raw_Hz, 2_000_000_000);

      Calibrate_LAPIC_Timer;

      Virt_Supported := (nh_x86_has_svm_npt = 1);
      if Virt_Supported then
         nh_x86_svm_enable_core
           (Unsigned_64 (To_Integer (Host_Save_Area (0)'Address)));
         Core_SVM_Ready (0) := True;
      end if;
      NakedCore.CPU.Initialize_Multicore
        (Max_Cores    => 4,
         Online_Cores => Online_NC);
      Online_Cores :=
        (if Natural (Online_NC) > Max_Cores then Max_Cores
         else Positive (Online_NC));
   end HW_Init_Platform;

   procedure HW_Publish_Boot_Ready is
      Prev : Unsigned_64 with Unreferenced;
   begin
      Ghost_Boot_Flag := True;
      NakedCore.CPU.Full_Memory_Barrier;
      Prev := NakedCore.CPU.Atomic_Fetch_Add_64 (Boot_Ready_Val'Address, 1);
      NakedCore.CPU.Full_Memory_Barrier;
   end HW_Publish_Boot_Ready;

   function HW_Is_Boot_Ready return Boolean is
   begin
      return NakedCore.CPU.Atomic_Load_64 (Boot_Ready_Val'Address) /= 0;
   end HW_Is_Boot_Ready;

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
      Ghost_Lock_Flag := True;
   end HW_Spin_Lock;

   procedure HW_Spin_Unlock is
   begin
      Ghost_Lock_Flag := False;
      NakedCore.CPU.Spin_Unlock (Global_Lock_Byte'Address);
   end HW_Spin_Unlock;

   procedure HW_Pause is
   begin
      NakedCore.CPU.Pause;
   end HW_Pause;

   --  ======================================================================
   --  3. Frame-Bounded NPT Installation & Memory Primitives
   --  ======================================================================
   procedure HW_Install_Cell_S2_Table
     (Cell  : Cell_ID;
      Table : S2_L2_Table)
   is
      PML4_PA : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (Cell_NPT_PML4 (Cell)'Address));
      PDPT_PA : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (Cell_NPT_PDPT (Cell)'Address));
      PD_PA   : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (Cell_NPT_PD (Cell)'Address));
   begin
      Build_X86_NPT_Hierarchy
        (Table    => Table,
         PDPT_PA  => PDPT_PA,
         PD_PA    => PD_PA,
         PML4_Out => Cell_NPT_PML4 (Cell),
         PDPT_Out => Cell_NPT_PDPT (Cell),
         PD_Out   => Cell_NPT_PD (Cell));

      VMCB_Write_U64 (Cell_VMCB (Cell), VMCB_Off_NCR3, PML4_PA);
      NakedCore.CPU.Full_Memory_Barrier;
      Cell_S2_Ready (Cell)  := True;
      Ghost_S2_Flags (Cell) := True;
   end HW_Install_Cell_S2_Table;

   procedure Scrub_Frame_Pages
     (Frame      : Allocatable_Frame_Index;
      Start_Page : Frame_Page_4K_Offset;
      Page_Count : Frame_Page_4K_Count)
   is
      Base_PA : constant Unsigned_64 :=
        Frame_To_Phys_Addr (Frame) + Unsigned_64 (Start_Page) * 4_096;
      Words   : constant Positive := Page_Count * 512;
      type U64_Window is array (1 .. Words) of Unsigned_64;
      Mem     : U64_Window
        with Address => To_Address (Integer_Address (Base_PA)), Import;
   begin
      for I in Mem'Range loop
         Mem (I) := 0;
      end loop;
   end Scrub_Frame_Pages;

   procedure Write_Frame_Page_U64
     (Frame   : Allocatable_Frame_Index;
      Page_4K : Frame_Page_4K_Offset;
      Content : Page_512_U64)
   is
      Page_PA : constant Unsigned_64 :=
        Frame_To_Phys_Addr (Frame) + Unsigned_64 (Page_4K) * 4_096;
      Dst     : Page_512_U64
        with Address => To_Address (Integer_Address (Page_PA)), Import;
   begin
      Dst := Content;
   end Write_Frame_Page_U64;

   procedure Hash_Or_Load_Embedded_Payload
     (Use_V2     : Boolean;
      Load_It    : Boolean;
      Code_Frame : Allocatable_Frame_Index;
      Sha_Out    : out Bytes_32)
   is
      S_Addr  : constant Integer_Address :=
        (if Use_V2 then To_Integer (Guest_V2_Start'Address)
         else To_Integer (Guest_V1_Start'Address));
      E_Addr  : constant Integer_Address :=
        (if Use_V2 then To_Integer (Guest_V2_End'Address)
         else To_Integer (Guest_V1_End'Address));
      Raw_Len : constant Integer_Address := E_Addr - S_Addr;
      Len     : constant Positive :=
        (if Raw_Len in 1 .. Integer_Address (Max_Payload_Bytes)
         then Positive (Raw_Len) else 1);
      Src     : Byte_Array (1 .. Len) with Address => To_Address (S_Addr), Import;
   begin
      if not Validate_Payload_Length (Integer (Raw_Len)) then
         Sha_Out := (others => 0);
         return;
      end if;

      if not Load_It then
         Compute_SHA256 (Src, Sha_Out);
      else
         declare
            Dest_PA : constant Unsigned_64 := Frame_To_Phys_Addr (Code_Frame);
            Dst     : Byte_Array (1 .. Len)
              with Address => To_Address (Integer_Address (Dest_PA)), Import;
         begin
            for I in 1 .. Len loop
               Dst (I) := Src (I);
            end loop;
            NakedCore.CPU.Full_Memory_Barrier;
            Compute_SHA256 (Dst, Sha_Out);
         end;
      end if;
   end Hash_Or_Load_Embedded_Payload;

   procedure HW_Get_Default_Payload_Hash
     (Use_V2_Payload  : Boolean;
      Payload_SHA_Out : out Bytes_32)
   is
   begin
      Hash_Or_Load_Embedded_Payload (Use_V2_Payload, False, 8, Payload_SHA_Out);
   end HW_Get_Default_Payload_Hash;

   procedure HW_Scrub_And_Load_Cell_Payload
     (Cell            : Cell_ID;
      Plan            : Cell_Scrub_Plan;
      Use_V2_Payload  : Boolean;
      Entry_PA_Out    : out Unsigned_64;
      Payload_SHA_Out : out Bytes_32)
   is
      Saved_NCR3  : constant Unsigned_64 :=
        VMCB_Read_U64 (Cell_VMCB (Cell), VMCB_Off_NCR3);
      Rogue_Frame : constant Allocatable_Frame_Index :=
        (if Plan.Code_Frame = 10 or else Plan.Data_Frame = 10 then 8 else 10);
      G_PML4      : Page_512_U64;
      G_PDPT      : Page_512_U64;
      G_PD        : Page_512_U64;
   begin
      Scrub_Frame_Pages
        (Plan.Code_Frame, Plan.Code_Start_Page_4K, Plan.Code_Page_Count_4K);
      Scrub_Frame_Pages
        (Plan.Data_Frame, Plan.Data_Start_Page_4K, Plan.Data_Page_Count_4K);

      Build_X86_Guest_Identity_PT (Plan.Data_Frame, G_PML4, G_PDPT, G_PD);
      Write_Frame_Page_U64 (Plan.Data_Frame, X86_Guest_PML4_Page_4K, G_PML4);
      Write_Frame_Page_U64 (Plan.Data_Frame, X86_Guest_PDPT_Page_4K, G_PDPT);
      Write_Frame_Page_U64 (Plan.Data_Frame, X86_Guest_PD_Page_4K,   G_PD);

      Hash_Or_Load_Embedded_Payload
        (Use_V2_Payload, True, Plan.Code_Frame, Payload_SHA_Out);

      Build_X86_Initial_VMCB
        (Cell               => Cell,
         Code_Frame         => Plan.Code_Frame,
         Data_Frame         => Plan.Data_Frame,
         Rogue_Target_Frame => Rogue_Frame,
         Saved_NCR3         => Saved_NCR3,
         VMCB_Out           => Cell_VMCB (Cell),
         GPRs_Out           => Cell_GPRs (Cell),
         Entry_PA_Out       => Entry_PA_Out);

      Build_X86_Initial_FXSAVE (Cell_FXSAVE (Cell));

      NakedCore.CPU.Full_Memory_Barrier;
      Cell_Load_Ready (Cell)  := True;
      Ghost_Load_Flags (Cell) := True;
   end HW_Scrub_And_Load_Cell_Payload;

   function HW_Read_Cell_Arena_Counter
     (Data_Frame : Allocatable_Frame_Index) return Unsigned_64
   is
      Counter_PA : constant Unsigned_64 := Frame_To_Phys_Addr (Data_Frame) + 8;
      Val        : Unsigned_64
        with Address => To_Address (Integer_Address (Counter_PA)), Import, Volatile;
   begin
      return Val;
   end HW_Read_Cell_Arena_Counter;

   function HW_Read_Cell_SIMD_Status
     (Data_Frame : Allocatable_Frame_Index) return Unsigned_64
   is
      Status_PA : constant Unsigned_64 := Frame_To_Phys_Addr (Data_Frame) + 16;
      Val       : Unsigned_64
        with Address => To_Address (Integer_Address (Status_PA)), Import, Volatile;
   begin
      return Val;
   end HW_Read_Cell_SIMD_Status;

   --  ======================================================================
   --  4. Hardware Timer-Preempted & Dedicated World-Switch Primitives
   --  ======================================================================
   procedure HW_Run_Guest_Quantum
     (Core              : Guest_Core_ID;
      Cell              : Cell_ID;
      Inject_Ret        : Boolean;
      Ret_Val0          : Unsigned_64;
      Ret_Val1          : Unsigned_64;
      Quantum_Ticks     : Budget_Ticks;
      Guest_Elapsed_Out : out Monotonic_Ticks;
      Ctx_Overhead_Out  : out Monotonic_Ticks;
      Exit_Info         : out Guest_Exit_Info)
   is
      VMCB_PA        : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (Cell_VMCB (Cell)'Address));
      Host_V_PA      : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (Host_VMSAVE_Area (Core)'Address));
      T0, T1, T2, T3 : Unsigned_64;
   begin
      if Quantum_Ticks <= 0 then
         --  Dedicated Mode Fast Path: zero periodic timer & zero unnecessary context-switch overhead!
         if Inject_Ret then
            Prepare_X86_Guest_Step (Cell_VMCB (Cell), Cell_GPRs (Cell), Ret_Val0, Ret_Val1);
         else
            VMCB_Write_U8 (Cell_VMCB (Cell), VMCB_Off_TLB_Control, 1);
         end if;
         nh_x86_svm_vmrun (VMCB_PA, Cell_GPRs (Cell)'Address);
         Decode_X86_Guest_Exit (Cell_VMCB (Cell), Cell_GPRs (Cell), Exit_Info);
         if Exit_Info.Kind = Exit_Timer_Preempt then
            nh_x86_svm_drain_intr;
         end if;
         Guest_Elapsed_Out := 0;
         Ctx_Overhead_Out  := 0;
         return;
      end if;

      T0 := NakedCore.Arch.X86_64.Platform.Clock_Ticks;

      if Inject_Ret then
         Prepare_X86_Guest_Step (Cell_VMCB (Cell), Cell_GPRs (Cell), Ret_Val0, Ret_Val1);
      else
         VMCB_Write_U8 (Cell_VMCB (Cell), VMCB_Off_TLB_Control, 1);
      end if;
      nh_x86_fxsave64 (Host_FXSAVE_Area (Core)'Address);
      nh_x86_fxrstor64 (Cell_FXSAVE (Cell)'Address);
      nh_x86_svm_vmsave (Host_V_PA);
      nh_x86_svm_vmload (VMCB_PA);

      Arm_LAPIC_OneShot (Quantum_Ticks);

      T1 := NakedCore.Arch.X86_64.Platform.Clock_Ticks;
      nh_x86_svm_vmrun (VMCB_PA, Cell_GPRs (Cell)'Address);
      T2 := NakedCore.Arch.X86_64.Platform.Clock_Ticks;

      Disarm_LAPIC_Timer;
      nh_x86_svm_vmsave (VMCB_PA);
      nh_x86_svm_vmload (Host_V_PA);
      nh_x86_fxsave64 (Cell_FXSAVE (Cell)'Address);
      nh_x86_fxrstor64 (Host_FXSAVE_Area (Core)'Address);

      --  Drain & EOI any pending LAPIC preemption IRQ/IPI safely with host state restored
      nh_x86_svm_drain_intr;

      Decode_X86_Guest_Exit (Cell_VMCB (Cell), Cell_GPRs (Cell), Exit_Info);
      T3 := NakedCore.Arch.X86_64.Platform.Clock_Ticks;

      Guest_Elapsed_Out := Clamp_Elapsed (T1, T2);
      Ctx_Overhead_Out  := Clamp_Elapsed (T0, T1) + Clamp_Elapsed (T2, T3);
   end HW_Run_Guest_Quantum;

   procedure HW_Run_Guest_Step
     (Cell      : Cell_ID;
      Ret_Val0  : Unsigned_64;
      Ret_Val1  : Unsigned_64;
      Exit_Info : out Guest_Exit_Info)
   is
      Dummy_G, Dummy_C : Monotonic_Ticks;
   begin
      HW_Run_Guest_Quantum
        (Core              => 1,
         Cell              => Cell,
         Inject_Ret        => True,
         Ret_Val0          => Ret_Val0,
         Ret_Val1          => Ret_Val1,
         Quantum_Ticks     => 0,
         Guest_Elapsed_Out => Dummy_G,
         Ctx_Overhead_Out  => Dummy_C,
         Exit_Info         => Exit_Info);
      pragma Unreferenced (Dummy_G, Dummy_C);
   end HW_Run_Guest_Step;

   procedure HW_Poweroff is
   begin
      NakedCore.Boot.Shutdown (Success => True);
   end HW_Poweroff;

end NakedHyper_HW;
